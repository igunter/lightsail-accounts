#!/usr/bin/env bash
#
# Lightsail Accounts - redirect every www. hostname to its non-www equivalent.
#
# Adds a single generic rule to each account's nginx vhost:
#
#   if ($host ~* ^www\.(.+)$) { return 301 $scheme://$1$request_uri; }
#
# It works for any domain on the account (no per-domain config), so
# www.example.com -> example.com for every name in server_name. The www names
# still need to be listed in server_name (Add Domain), have DNS pointing at this
# server, and be on the SSL certificate - otherwise the redirect is never reached.
#
# Vhosts created by create.sh already contain the rule (see nginx-vhost.template).
# This inserts it into older vhosts that don't. It only ever inserts new lines
# straight after each "server {" line, so certbot's ssl_certificate directives
# are never rewritten. Each changed file is backed up first, nginx is tested,
# and everything is rolled back if the test fails. Safe to run repeatedly.
#
# Usage: sudo bash redirect-www.sh
# Can be run directly, or is invoked by index.sh's "Redirect www" option.

set -euo pipefail

BASE_DIR="/var/www"
NGINX_CONF_D="/etc/nginx/conf.d"
REDIRECT_MARKER="# lightsail-accounts: www redirect (managed - do not remove)"

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "This script must be run as root (try: sudo bash redirect-www.sh)."
        exit 1
    fi
}

write_snippet() {
    cat > "$1" <<'EOF'
    # lightsail-accounts: www redirect (managed - do not remove)
    if ($host ~* ^www\.(.+)$) {
        return 301 $scheme://$1$request_uri;
    }
EOF
}

reload_nginx() {
    systemctl reload nginx 2>/dev/null || service nginx reload 2>/dev/null || true
}

redirect_www() {
    require_root

    local snippet_file
    snippet_file="$(mktemp)"
    write_snippet "$snippet_file"
    trap 'rm -f "$snippet_file"' EXIT

    local patched=0 skipped=0
    local -a backups=() changed=()
    local entry username vhost backup tmp

    for entry in "$BASE_DIR"/*/; do
        [ -d "$entry" ] || continue
        username="$(basename "$entry")"
        [[ "$username" == _* ]] && continue

        vhost="${NGINX_CONF_D}/${username}.conf"
        if [ ! -f "$vhost" ]; then
            echo "skip     ${username} (no vhost)"
            skipped=$((skipped + 1))
            continue
        fi
        if grep -qF "$REDIRECT_MARKER" "$vhost"; then
            echo "skip     ${username} (already redirecting www)"
            skipped=$((skipped + 1))
            continue
        fi

        backup="${vhost}.bak-$(date +%s)"
        tmp="$(mktemp)"
        if ! awk -v snip="$snippet_file" '
            { print }
            /^[[:space:]]*server[[:space:]]*\{/ {
                while ((getline line < snip) > 0) print line
                close(snip)
                found = 1
            }
            END { exit !found }
        ' "$vhost" > "$tmp"; then
            echo "skip     ${username} (no \"server {\" line found in ${vhost})"
            rm -f "$tmp"
            skipped=$((skipped + 1))
            continue
        fi

        cp "$vhost" "$backup"
        cat "$tmp" > "$vhost"
        rm -f "$tmp"
        backups+=("$backup")
        changed+=("$vhost")
        echo "patched  ${username}"
        patched=$((patched + 1))
    done

    if [ "$patched" -gt 0 ] && command -v nginx &>/dev/null; then
        if nginx -t &>/dev/null; then
            reload_nginx
            echo ""
            echo "nginx reloaded."
        else
            echo ""
            echo "nginx config test failed - reverting every vhost changed by this run."
            local i
            for i in "${!changed[@]}"; do
                cp "${backups[$i]}" "${changed[$i]}"
            done
            exit 1
        fi
    fi

    echo ""
    echo "Done. Patched ${patched}, skipped ${skipped}. Every www. hostname now redirects to the non-www domain (301)."
}

# Allow this script to be sourced (e.g. by index.sh) without auto-running.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    redirect_www
fi
