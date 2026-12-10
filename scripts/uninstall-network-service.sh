#!/bin/zsh
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run with sudo: sudo $0"
    exit 1
fi

PF_MAIN="/etc/pf.conf"
PF_ANCHOR="/etc/pf.anchors/com.ipfeat"
LEGACY_PF_ANCHOR="/etc/pf.anchors/com.ipinformer"
PF_BACKUP=$(/usr/bin/mktemp)
PF_NEXT=$(/usr/bin/mktemp)
PF_COMMITTED=false

cleanup() {
    local status=$?
    if [[ "$PF_COMMITTED" != true && -s "$PF_BACKUP" ]]; then
        /bin/cp "$PF_BACKUP" "$PF_MAIN" 2>/dev/null || true
    fi
    /bin/rm -f "$PF_BACKUP" "$PF_NEXT"
    return "$status"
}
trap cleanup EXIT

/bin/launchctl bootout system /Library/LaunchDaemons/com.ipfeat.network.plist 2>/dev/null || true
/bin/launchctl bootout system /Library/LaunchDaemons/com.ipfeat.updater.plist 2>/dev/null || true
/bin/launchctl bootout system /Library/LaunchDaemons/com.ipinformer.network.plist 2>/dev/null || true
/bin/launchctl bootout system /Library/LaunchDaemons/com.ipinformer.updater.plist 2>/dev/null || true

# Removing only the in-memory anchor is not sufficient: a later PF reload
# would read the rules from disk and restore the kill switch without a TUN.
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
    [[ ! -f /Library/LaunchDaemons/com.ipfeat.network.plist ]] || \
        /bin/launchctl bootstrap system /Library/LaunchDaemons/com.ipfeat.network.plist 2>/dev/null || true
    [[ ! -f /Library/LaunchDaemons/com.ipfeat.updater.plist ]] || \
        /bin/launchctl bootstrap system /Library/LaunchDaemons/com.ipfeat.updater.plist 2>/dev/null || true
    echo "Could not reload PF without the ipFeat rules; the previous PF configuration was restored."
    exit 1
fi
PF_COMMITTED=true
/sbin/pfctl -a com.ipfeat -F all 2>/dev/null || true
/sbin/pfctl -a com.ipinformer -F all 2>/dev/null || true
/bin/rm -f "$PF_ANCHOR" "$LEGACY_PF_ANCHOR"

/bin/rm -f /Library/LaunchDaemons/com.ipfeat.network.plist
/bin/rm -f /Library/LaunchDaemons/com.ipfeat.updater.plist
/bin/rm -f /Library/LaunchDaemons/com.ipinformer.network.plist
/bin/rm -f /Library/LaunchDaemons/com.ipinformer.updater.plist
/bin/rm -f "/Library/Application Support/ipFeat/ipfeat-supervisor.sh"
/bin/rm -f "/Library/Application Support/ipFeat/ipfeat-pf-template.conf"
/bin/rm -f "/Library/Application Support/ipFeat/ipfeat-pf-bootstrap.conf"
/bin/rm -f "/Library/Application Support/ipFeat/tun-interface" "/Library/Application Support/ipFeat/tun-interface.new"
/bin/rm -f "/Library/Application Support/ipFeat/ipFeatUpdater"
/bin/rm -f "/Library/Application Support/ipFeat/native-engine/selection" \
    "/Library/Application Support/ipFeat/native-engine/ready" \
    "/Library/Application Support/ipFeat/native-policy-applied" \
    "/Library/Application Support/ipFeat/native-engine/profile.json" \
    "/Library/Application Support/ipFeat/native-engine/ipfeat-engine"
/bin/rm -f /usr/local/bin/ipfeat-recover
/usr/bin/dscl . -delete /Groups/_ipfeat_engine 2>/dev/null || true

echo "Service removed and kill switch cleared."
echo "The ipFeat PF declarations and on-disk anchor were removed."
