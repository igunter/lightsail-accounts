#!/usr/bin/env bash
#
# Lightsail Accounts - turn SSL off for an account (the reverse of enable-ssl.sh).
#
# certbot --nginx edits the vhost in place (listen 443 ssl, ssl_certificate lines,
# an HTTP->HTTPS redirect and a second port-80 server block) and has no command to
# undo that for nginx. So this rebuilds the account's vhost from
# nginx-vhost.template - keeping its domains, webroot and php-fpm socket - which
# drops every certbot edit at once. It then deletes the Let's Encrypt certificate,
# otherwise certbot's renewal job would put the SSL directives straight back.
#
# Anything hand-added to the vhost (extra locations, headers, ...) is NOT carried
# over. The original is saved next to it as <name>.conf.bak-<timestamp>.
#
# The vhost is only replaced if `nginx -t` passes; otherwise it is restored.
# Only certificates under /etc/letsencrypt/live are handled - a vhost using any
# other certificate is left untouched.
#
# Usage: sudo bash disable-ssl.sh
# Can be run directly, or is invoked by index.sh's "Disable SSL" option.

set -euo pipefail

BASE_DIR="/var/www"
ACCOUNT_META_FILE=".account"
NGINX_CONF_D="/etc/nginx/conf.d"
PHP_SOCK_GLOB="/run/php/php*-fpm.sock"
TEMPLATE_FILE="$(dirname "$0")/nginx-vhost.template"
DEACTIVATED_ROOT="/var/www/_deactivated"
DOMAIN_RE='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "This script must be run as root (try: sudo bash disable-ssl.sh)."
        exit 1
    fi
}

vhost_has_ssl() {
    grep -qE '(^|[^#[:alnum:]_])ssl_certificate[[:space:]]' "$1"
}

prompt_username() {
    while true; do
        read -rp "Username to disable SSL for: " USERNAME
        if [ ! -d "${BASE_DIR}/${USERNAME}" ]; then
            echo "No account found at ${BASE_DIR}/${USERNAME}."
            continue
        fi
        VHOST="${NGINX_CONF_D}/${USERNAME}.conf"
        if [ ! -f "$VHOST" ]; then
            echo "No nginx vhost found at ${VHOST}."
            continue
        fi
        if ! vhost_has_ssl "$VHOST"; then
            echo "Account '${USERNAME}' is not using SSL (no ssl_certificate in its vhost)."
            continue
        fi
        break
    done
}

# Certificate name from the vhost's ssl_certificate line. Refuses anything that
# isn't a Let's Encrypt (certbot-managed) certificate.
find_cert_name() {
    local cert_path
    cert_path="$(grep -E '(^|[^#[:alnum:]_])ssl_certificate[[:space:]]' "$VHOST" | grep -v ssl_certificate_key | head -n1 | sed -E 's/^[[:space:]]*ssl_certificate[[:space:]]+([^;]+);.*/\1/')"
    if [[ "$cert_path" =~ ^/etc/letsencrypt/live/([^/]+)/ ]]; then
        CERT_NAME="${BASH_REMATCH[1]}"
    else
        echo "The vhost uses a certificate outside /etc/letsencrypt/live (${cert_path:-unknown}) - not managed by certbot, so it is left untouched."
        exit 1
    fi
}

# Every host on a server_name line (certbot repeats them in its extra server block).
vhost_domains() {
    grep -E '(^|[^#[:alnum:]_])server_name[[:space:]]' "$VHOST" \
        | sed -E 's/^.*server_name[[:space:]]+([^;]+);.*/\1/' \
        | tr -s '[:space:]' '\n' \
        | grep -E "$DOMAIN_RE" | awk '!seen[$0]++' || true
}

read_primary_domain() {
    local meta_path="${BASE_DIR}/${USERNAME}/${ACCOUNT_META_FILE}" meta_domain=""
    if [ -f "$meta_path" ]; then
        meta_domain="$(sed -nE 's/^DOMAIN="([^"]*)".*/\1/p' "$meta_path" | head -n1)"
    fi
    ALL_DOMAINS="$(vhost_domains | tr '\n' ' ' | sed 's/ $//')"
    if [ -z "$ALL_DOMAINS" ]; then
        echo "Could not find any domain on a server_name line in ${VHOST}."
        exit 1
    fi
    # Primary first, so the rebuilt server_name keeps the order create.sh writes it in.
    if [ -n "$meta_domain" ] && [[ " $ALL_DOMAINS " == *" $meta_domain "* ]]; then
        local d rest=""
        for d in $ALL_DOMAINS; do
            [ "$d" = "$meta_domain" ] || rest="${rest} ${d}"
        done
        ALL_DOMAINS="${meta_domain}${rest}"
    fi
}

detect_php_sock() {
    local sock
    for sock in $PHP_SOCK_GLOB; do
        if [ -S "$sock" ]; then
            echo "$sock"
            return 0
        fi
    done
    return 1
}

confirm_disable() {
    echo ""
    echo "About to turn SSL off for '${USERNAME}':"
    echo "  Domains:      ${ALL_DOMAINS}"
    echo "  Certificate:  ${CERT_NAME} (will be deleted)"
    echo ""
    echo "The vhost is rebuilt from the template, so any hand-added nginx directives are dropped"
    echo "(the original is kept as a .bak file). https:// links will stop working."
    read -rp "Type '${USERNAME}' to confirm: " confirm_input
    if [ "$confirm_input" != "$USERNAME" ]; then
        echo "Confirmation did not match. Aborting - nothing was changed."
        exit 1
    fi
}

reload_nginx() {
    systemctl reload nginx 2>/dev/null || service nginx reload 2>/dev/null || true
}

rebuild_vhost() {
    local home="${BASE_DIR}/${USERNAME}"
    local webroot php_sock

    # Keep what the account is already using; fall back to what create.sh would pick.
    webroot="$(grep -E '^[[:space:]]*root[[:space:]]' "$VHOST" | head -n1 | sed -E 's/^[[:space:]]*root[[:space:]]+([^;]+);.*/\1/')"
    webroot="${webroot:-${home}/public}"
    php_sock="$(grep -oE 'fastcgi_pass[[:space:]]+unix:[^;]+' "$VHOST" | head -n1 | sed -E 's/^fastcgi_pass[[:space:]]+unix://')"
    if [ -z "$php_sock" ] && ! php_sock="$(detect_php_sock)"; then
        echo "No php-fpm socket found in the vhost or matching ${PHP_SOCK_GLOB} - cannot rebuild it."
        exit 1
    fi

    if [ ! -f "$TEMPLATE_FILE" ]; then
        echo "nginx vhost template not found: ${TEMPLATE_FILE}."
        exit 1
    fi

    VHOST_BACKUP="${VHOST}.bak-$(date +%s)"
    cp "$VHOST" "$VHOST_BACKUP"

    local content
    content="$(cat "$TEMPLATE_FILE")"
    content="${content//%%DOMAIN%%/$ALL_DOMAINS}"
    content="${content//%%WEBROOT%%/$webroot}"
    content="${content//%%PHP_SOCK%%/$php_sock}"
    content="${content//%%HOME%%/$home}"
    content="${content//%%DEACTIVATED_ROOT%%/$DEACTIVATED_ROOT}"
    printf '%s\n' "$content" > "$VHOST"

    if command -v nginx &>/dev/null; then
        if nginx -t &>/dev/null; then
            reload_nginx
        else
            echo "nginx config test failed with the rebuilt vhost - restoring the original."
            cp "$VHOST_BACKUP" "$VHOST"
            exit 1
        fi
    fi
}

delete_certificate() {
    if ! command -v certbot &>/dev/null; then
        echo "certbot is not installed - the certificate ${CERT_NAME} was not deleted."
        return
    fi
    if ! certbot delete --cert-name "$CERT_NAME" --non-interactive; then
        echo "WARNING: certbot could not delete ${CERT_NAME}. SSL is off in nginx, but its renewal job may re-add the SSL directives."
        echo "         Run: sudo certbot delete --cert-name ${CERT_NAME}"
    fi
}

mark_ssl_off() {
    local meta_path="${BASE_DIR}/${USERNAME}/${ACCOUNT_META_FILE}"
    [ -f "$meta_path" ] || return 0
    if grep -qE '^SSL=' "$meta_path"; then
        sed -i -E 's/^SSL=.*/SSL="no"/' "$meta_path"
    else
        printf 'SSL="no"\n' >> "$meta_path"
    fi
}

disable_ssl() {
    require_root
    prompt_username
    find_cert_name
    read_primary_domain
    confirm_disable

    rebuild_vhost
    delete_certificate
    mark_ssl_off

    echo ""
    echo "SSL disabled for '${USERNAME}'."
    echo "  Domains: ${ALL_DOMAINS}"
    echo "  Served over plain HTTP only. Original vhost saved at ${VHOST_BACKUP}."
}

# Allow this script to be sourced (e.g. by index.sh) without auto-running.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    disable_ssl
fi
