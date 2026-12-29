#!/bin/sh
set -eu

find_apparmor_parser() {
    if [ -x /usr/sbin/apparmor_parser ]; then
        printf '%s\n' /usr/sbin/apparmor_parser
    elif command -v apparmor_parser >/dev/null 2>&1; then
        command -v apparmor_parser
    fi
}

case "${1:-}" in
    remove)
        APP_PROFILE="/etc/apparmor.d/zctr"
        aa_parser=$(find_apparmor_parser)
        if [ -f "$APP_PROFILE" ] && [ -f /etc/apparmor.d/abi/4.0 ] && [ -n "$aa_parser" ]; then
            aa_active=0
            if command -v aa-enabled >/dev/null 2>&1; then
                if aa-enabled --quiet 2>/dev/null; then
                    aa_active=1
                fi
            elif [ -d /sys/kernel/security/apparmor ]; then
                aa_active=1
            fi
            if [ "$aa_active" -eq 1 ]; then
                "$aa_parser" -R -T "$APP_PROFILE" 2>/dev/null || true
            fi
        fi
        ;;
    purge)
        if [ ! -e /etc/apparmor.d/zctr ]; then
            rm -f /etc/apparmor.d/disable/zctr || true
            rm -f /etc/apparmor.d/force-complain/zctr || true
            rm -f /etc/apparmor.d/local/zctr || true
            rm -f /var/cache/apparmor/*/zctr || true
            rmdir /etc/apparmor.d/disable 2>/dev/null || true
            rmdir /etc/apparmor.d/local 2>/dev/null || true
            rmdir /etc/apparmor.d 2>/dev/null || true
        fi
        ;;
esac
