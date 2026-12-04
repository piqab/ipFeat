#!/bin/zsh
set -euo pipefail

LABEL="com.ipfeat.network"
ANCHOR="com.ipfeat"
PF_MAIN="/etc/pf.conf"
PF_ANCHOR="/etc/pf.anchors/com.ipfeat"
LEGACY_PF_ANCHOR="/etc/pf.anchors/com.ipinformer"

if [[ $EUID -ne 0 ]]; then
    echo "Run with sudo: sudo ipfeat-recover"
    exit 1
fi

/bin/launchctl bootout system "/Library/LaunchDaemons/$LABEL.plist" 2>/dev/null || true
/bin/launchctl bootout system /Library/LaunchDaemons/com.ipfeat.updater.plist 2>/dev/null || true
/bin/rm -f "/Library/LaunchDaemons/$LABEL.plist" /Library/LaunchDaemons/com.ipfeat.updater.plist

PF_BACKUP=$(/usr/bin/mktemp)
PF_NEXT=$(/usr/bin/mktemp)
trap '/bin/rm -f "$PF_BACKUP" "$PF_NEXT"' EXIT
/bin/cp "$PF_MAIN" "$PF_BACKUP"
/usr/bin/sed -E \
    -e '/^[[:space:]]*anchor[[:space:]]+"com\.(ipfeat|ipinformer)"[[:space:]]*$/d' \
    -e '/^[[:space:]]*load[[:space:]]+anchor[[:space:]]+"com\.(ipfeat|ipinformer)"[[:space:]]+from[[:space:]]+"\/etc\/pf\.anchors\/com\.(ipfeat|ipinformer)"[[:space:]]*$/d' \
    "$PF_MAIN" > "$PF_NEXT"
/sbin/pfctl -nf "$PF_NEXT"
/bin/cp "$PF_NEXT" "$PF_MAIN"
if ! /sbin/pfctl -f "$PF_MAIN"; then
    /bin/cp "$PF_BACKUP" "$PF_MAIN"
    /sbin/pfctl -f "$PF_MAIN" >/dev/null 2>&1 || true
    echo "Could not reload PF without the ipFeat rules; the previous PF configuration was restored."
    exit 1
fi
/sbin/pfctl -a "$ANCHOR" -F all 2>/dev/null || true
/sbin/pfctl -a com.ipinformer -F all 2>/dev/null || true
/bin/rm -f "$PF_ANCHOR" "$LEGACY_PF_ANCHOR"
/bin/rm -f "/Library/Application Support/ipFeat/tun-interface" "/Library/Application Support/ipFeat/tun-interface.new"
echo "ipFeat network services were disabled and their persistent PF rules were removed."
echo "Reinstall the services from ipFeat before using managed routing again."
