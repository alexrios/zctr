#!/bin/sh
set -eu

find_apparmor_parser() {
    if [ -x /usr/sbin/apparmor_parser ]; then
        printf '%s\n' /usr/sbin/apparmor_parser
    elif command -v apparmor_parser >/dev/null 2>&1; then
        command -v apparmor_parser
    fi
}

if [ "${1:-}" = "configure" ]; then
    APP_PROFILE="/etc/apparmor.d/zctr"
    DISABLE_LINK="/etc/apparmor.d/disable/zctr"
    if [ -f "$APP_PROFILE" ]; then
        aa_parser=$(find_apparmor_parser)
        if [ -f /etc/apparmor.d/abi/4.0 ]; then
            # Re-enable profile after dist-upgrade from AppArmor 3.x if we disabled it.
            if [ -L "$DISABLE_LINK" ] && [ "$(readlink "$DISABLE_LINK")" = "../zctr" ]; then
                rm -f "$DISABLE_LINK"
            fi
            LOCAL_APP_PROFILE="/etc/apparmor.d/local/zctr"
            if [ ! -e "$LOCAL_APP_PROFILE" ]; then
                mkdir -p /etc/apparmor.d/local
                install --mode 0644 /dev/null "$LOCAL_APP_PROFILE"
            fi
            if [ -n "$aa_parser" ]; then
                aa_active=0
                if command -v aa-enabled >/dev/null 2>&1; then
                    if aa-enabled --quiet 2>/dev/null; then
                        aa_active=1
                    fi
                elif [ -d /sys/kernel/security/apparmor ]; then
                    aa_active=1
                fi
                if [ "$aa_active" -eq 1 ]; then
                    "$aa_parser" -r -T -W "$APP_PROFILE" || true
                fi
            fi
        elif [ -n "$aa_parser" ] || [ -d /etc/apparmor.d/disable ]; then
            # AppArmor 3.x (e.g. Debian 12, Ubuntu 22.04) lacks abi/4.0 and userns;
            # disable the profile so apparmor.service does not fail on reload/reboot.
            if [ ! -e "$DISABLE_LINK" ] && [ ! -L "$DISABLE_LINK" ]; then
                mkdir -p /etc/apparmor.d/disable
                ln -s ../zctr "$DISABLE_LINK"
            fi
        fi
    fi
fi
