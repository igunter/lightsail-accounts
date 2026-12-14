#!/usr/bin/env bash
#
# Lightsail Accounts - remove an extra domain from an existing account.
#
# Only domains tracked in ALT_DOMAINS (added via add-domain.sh) can be
# removed here - the account's primary DOMAIN (set at create time) can't be,
# since the vhost file, .account metadata and SSL cert are all keyed off it.
# To retire the primary domain, use add-domain.sh to add its replacement
# first, then delete and recreate the account once traffic has moved.
#
# Usage: sudo bash remove-domain.sh
# Can be run directly, or is invoked by index.sh's "Remove Domain" option.

set -euo pipefail

BASE_DIR="/var/www"
ACCOUNT_META_FILE=".account"
NGINX_CONF_D="/etc/nginx/conf.d"
DOMAIN_RE='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "This script must be run as root (try: sudo bash remove-domain.sh)."
        exit 1
    fi
}

read_account_meta() {
    local meta_path="${BASE_DIR}/${USERNAME}/${ACCOUNT_META_FILE}"

    DOMAIN="-"
    ALT_DOMAINS=""
    SSL="-"
    STATUS="unknown"
    CREATED="-"

    if [ -f "$meta_path" ]; then
        # shellcheck disable=SC1090
        source "$meta_path"
    fi
}

write_account_meta() {
    local meta_path="${BASE_DIR}/${USERNAME}/${ACCOUNT_META_FILE}"
    cat > "$meta_path" <<EOF
DOMAIN="${DOMAIN}"
ALT_DOMAINS="${ALT_DOMAINS}"
SSL="${SSL}"
STATUS="${STATUS}"
CREATED="${CREATED}"
EOF
    chown admin:www-data "$meta_path" 2>/dev/null || true
}

prompt_username() {
    while true; do
        read -rp "Username to remove a domain from: " USERNAME
        if [ ! -d "${BASE_DIR}/${USERNAME}" ]; then
            echo "No account found at ${BASE_DIR}/${USERNAME}."
            continue
        fi
        if [ ! -f "${NGINX_CONF_D}/${USERNAME}.conf" ]; then
            echo "No nginx vhost found at ${NGINX_CONF_D}/${USERNAME}.conf."
            continue
        fi

        read_account_meta
        if [ -z "$ALT_DOMAINS" ]; then
            echo "Account '${USERNAME}' has no extra domains to remove (only its primary domain, ${DOMAIN})."
            continue
        fi
        break
    done
}

prompt_remove_domain() {
    while true; do
        echo "Extra domains on '${USERNAME}': ${ALT_DOMAINS}"
        read -rp "Domain to remove: " REMOVE_DOMAIN
        if [ "$REMOVE_DOMAIN" = "$DOMAIN" ]; then
            echo "'${DOMAIN}' is the primary domain and can't be removed here (see add-domain.sh header for why)."
            continue
        fi
        if [[ ! " $ALT_DOMAINS " == *" $REMOVE_DOMAIN "* ]]; then
            echo "'${REMOVE_DOMAIN}' is not one of this account's extra domains."
            continue
        fi
        break
    done
}

compute_remaining_domains() {
    REMAINING_ALT_DOMAINS=""
    local d
    for d in $ALT_DOMAINS; do
        [ "$d" = "$REMOVE_DOMAIN" ] && continue
        REMAINING_ALT_DOMAINS="${REMAINING_ALT_DOMAINS} ${d}"
    done
    REMAINING_ALT_DOMAINS="$(echo "$REMAINING_ALT_DOMAINS" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//')"
}

update_vhost_server_name() {
    local vhost_path="${NGINX_CONF_D}/${USERNAME}.conf"
    VHOST_BACKUP="${vhost_path}.bak-$(date +%s)"
    cp "$vhost_path" "$VHOST_BACKUP"

    # Take only this domain off each server_name line that lists it, leaving
    # every other name (and block) as it is.
    local tmp status=0
    tmp="$(mktemp)"
    awk -v removed="$REMOVE_DOMAIN" '
        /^[[:space:]]*server_name[[:space:]]+[^;]*;/ {
            semi = index($0, ";")
            n = split(substr($0, 1, semi - 1), names)
            kept = ""
            hit = 0
            for (i = 2; i <= n; i++) {
                if (names[i] == removed) hit = 1
                else kept = kept " " names[i]
            }
            if (hit) {
                found = 1
                if (kept == "") empty = 1
                match($0, /^[[:space:]]*/)
                $0 = substr($0, 1, RLENGTH) "server_name" kept substr($0, semi)
            }
        }
        { print }
        END { exit empty ? 2 : (found ? 0 : 1) }
    ' "$vhost_path" > "$tmp" || status=$?

    if [ "$status" -ne 0 ]; then
        if [ "$status" -eq 2 ]; then
            echo "A server block in ${vhost_path} serves only ${REMOVE_DOMAIN} - nothing was changed. Remove that block manually."
        else
            echo "No server_name line in ${vhost_path} lists ${REMOVE_DOMAIN} - nothing was changed. Check the vhost manually."
        fi
        rm -f "$tmp" "$VHOST_BACKUP"
        exit 1
    fi
    cat "$tmp" > "$vhost_path"
    rm -f "$tmp"
}

revert_vhost() {
    if [ -n "${VHOST_BACKUP:-}" ] && [ -f "$VHOST_BACKUP" ]; then
        cp "$VHOST_BACKUP" "${NGINX_CONF_D}/${USERNAME}.conf"
        reload_nginx
    fi
}

reload_nginx() {
    if command -v nginx &>/dev/null; then
        if nginx -t &>/dev/null; then
            systemctl reload nginx 2>/dev/null || service nginx reload 2>/dev/null || true
        else
            echo "nginx config test failed for ${NGINX_CONF_D}/${USERNAME}.conf - check it manually."
            return 1
        fi
    fi
}

# Name of the certificate the vhost actually uses, which certbot may have
# suffixed (e.g. example.com-0002) and so can differ from the primary domain.
find_cert_name() {
    local vhost_path="${NGINX_CONF_D}/${USERNAME}.conf" names
    names="$(sed -nE 's#^[[:space:]]*ssl_certificate[[:space:]]+/etc/letsencrypt/live/([^/]+)/.*#\1#p' "$vhost_path" | sort -u)"
    if [ -z "$names" ] || [[ "$names" == *$'\n'* ]]; then
        echo "Expected ${vhost_path} to use exactly one Let's Encrypt certificate, found: ${names:-none}."
        echo "Nothing was changed - update the domains and certificate manually."
        exit 1
    fi
    CERT_NAME="$names"
}

# Every domain on any server_name line, so the certificate keeps covering names
# that are in the vhost but not in .account (e.g. a hand-added redirect block).
vhost_domains() {
    sed -nE 's/^[[:space:]]*server_name[[:space:]]+([^;]+);.*/\1/p' "${NGINX_CONF_D}/${USERNAME}.conf" \
        | tr -s '[:space:]' '\n' \
        | grep -E "$DOMAIN_RE" | awk '!seen[$0]++'
}

shrink_ssl_cert() {
    if [ "$SSL" != "yes" ]; then
        return
    fi
    if ! command -v certbot &>/dev/null; then
        echo "certbot is not installed - server_name was updated, but the SSL certificate for ${DOMAIN} still lists ${REMOVE_DOMAIN}. Remove it from the cert manually."
        return
    fi

    local -a certbot_args=(--nginx --cert-name "$CERT_NAME" --expand --non-interactive --agree-tos --redirect --no-eff-email --register-unsafely-without-email)
    local d
    for d in $(vhost_domains); do
        certbot_args+=(-d "$d")
    done

    echo "Reissuing SSL certificate for ${DOMAIN} without ${REMOVE_DOMAIN}..."
    if ! certbot "${certbot_args[@]}"; then
        echo "certbot failed to reissue the certificate without ${REMOVE_DOMAIN} - reverting the vhost change."
        revert_vhost
        exit 1
    fi
}

remove_domain() {
    require_root
    prompt_username
    prompt_remove_domain
    compute_remaining_domains

    if [ "$SSL" = "yes" ]; then
        find_cert_name
    fi
    update_vhost_server_name
    if ! reload_nginx; then
        revert_vhost
        exit 1
    fi

    shrink_ssl_cert

    ALT_DOMAINS="$REMAINING_ALT_DOMAINS"
    write_account_meta

    echo ""
    echo "Domain '${REMOVE_DOMAIN}' removed from '${USERNAME}'."
    echo "  Primary domain: ${DOMAIN}"
    if [ -n "$ALT_DOMAINS" ]; then
        echo "  Remaining extra domains: ${ALT_DOMAINS}"
    else
        echo "  No extra domains remain."
    fi
}

# Allow this script to be sourced (e.g. by index.sh) without auto-running.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    remove_domain
fi
