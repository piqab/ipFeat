#!/bin/zsh
set -euo pipefail

if [[ $EUID -ne 0 || ( $# -eq 0 ) ]]; then
    echo "Usage: sudo $0 --install [PATCH_REVISION] | --remove"
    exit 1
fi
PATCH_REVISION="${2:-25}"
if [[ ( "$1" == "--install" && $# -le 2 && "$PATCH_REVISION" =~ '^(7|8|9|1[0-9]|2[0-5])$' ) ||
      ( "$1" == "--remove" && $# -eq 1 ) ]]; then
    :
else
    echo "Usage: sudo $0 --install [PATCH_REVISION] | --remove"
    exit 1
fi

SCRIPT_DIR="${0:A:h}"
RESOURCE_DIR="${SCRIPT_DIR:h}"
ENGINES="/Library/Application Support/ipFeat/engines"
OLD_ENGINES="/Library/Application Support/IPInformer/engines"
CURRENT="$ENGINES/current"
PATCH_TARGET="$ENGINES/1.14.4-ipfeat-$PATCH_REVISION/sing-box-1.14.4-ipfeat-$PATCH_REVISION"
PREVIOUS_FILE="$ENGINES/ipfeat-previous"
INSTALLER="$SCRIPT_DIR/install-network-service.sh"
SERVICE_PLIST="/Library/LaunchDaemons/com.ipfeat.network.plist"
SERVICE_LABEL="system/com.ipfeat.network"
TUN_STATE="${ENGINES:h}/tun-interface"
TARGET_USER="${SUDO_USER:-$(/usr/bin/stat -f %Su /dev/console)}"
TARGET_HOME=$(/usr/bin/dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory | /usr/bin/awk '{print $2}')
USER_CONFIG="$TARGET_HOME/Library/Application Support/ipFeat"

# Preserve the old engine and its official rollback binary before changing the
# active symlink. Updating a patch only restarts the existing managed service.
if [[ -d "$OLD_ENGINES" ]]; then
    /bin/mkdir -p "$ENGINES"
    for item in "$OLD_ENGINES"/*; do
        [[ -e "$item" || -L "$item" ]] || continue
        target="$ENGINES/${item:t}"
        [[ -e "$target" || -L "$target" ]] || /usr/bin/ditto "$item" "$target"
    done
fi
if [[ -L "$CURRENT" ]]; then
    old_target=$(/usr/bin/readlink "$CURRENT")
    if [[ "$old_target" == "$OLD_ENGINES"/* ]]; then
        /bin/ln -sfn "$ENGINES${old_target#$OLD_ENGINES}" "$CURRENT"
    fi
fi
if [[ ! -f "$PREVIOUS_FILE" && -f "$ENGINES/ipinformer-previous" ]]; then
    previous=$(/bin/cat "$ENGINES/ipinformer-previous")
    if [[ "$previous" == "$OLD_ENGINES"/* ]]; then
        previous="$ENGINES${previous#$OLD_ENGINES}"
    fi
    /bin/echo "$previous" > "$PREVIOUS_FILE"
    /bin/chmod 600 "$PREVIOUS_FILE"
fi

switch_current() {
    /bin/rm -f "$CURRENT.new"
    /bin/ln -s "$1" "$CURRENT.new"
    /bin/mv -f "$CURRENT.new" "$CURRENT"
}

is_patched_engine() {
    [[ -x "$1" ]] && "$1" version | /usr/bin/grep -Eq '(ipFeat|IPInformer) patch: 1\.14\.4-'
}

uses_live_service() {
    [[ -f "$SERVICE_PLIST" && -f "${ENGINES:h}/ipfeat-pf-template.conf" &&
       -f "${ENGINES:h}/ipfeat-pf-bootstrap.conf" ]] || return 1
    local plist_tool=/usr/libexec/PlistBuddy
    if "$plist_tool" -c 'Print :GroupName' "$SERVICE_PLIST" >/dev/null 2>&1; then
        return 1
    fi
    [[ $("$plist_tool" -c 'Print :ProgramArguments:1' "$SERVICE_PLIST" 2>/dev/null) == "$CURRENT" &&
       $("$plist_tool" -c 'Print :ProgramArguments:2' "$SERVICE_PLIST" 2>/dev/null) == "$USER_CONFIG/sing-box-base.json" &&
       $("$plist_tool" -c 'Print :ProgramArguments:3' "$SERVICE_PLIST" 2>/dev/null) == "$USER_CONFIG/sing-box-policy.json" ]] &&
        /bin/launchctl print "$SERVICE_LABEL" >/dev/null 2>&1
}

restart_managed_service() {
    /bin/rm -f "$TUN_STATE"
    /bin/launchctl kickstart -k "$SERVICE_LABEL" || return 1
    local attempt
    for attempt in {1..60}; do
        if /bin/launchctl print "$SERVICE_LABEL" >/dev/null 2>&1 && [[ -f "$TUN_STATE" ]]; then
            local interface
            interface=$(/usr/bin/tr -d '[:space:]' < "$TUN_STATE")
            if [[ "$interface" =~ '^utun[0-9]+$' ]] && \
               /sbin/ifconfig "$interface" 2>/dev/null | \
                   /usr/bin/grep -Eq '^[[:space:]]*inet 172\.19\.0\.1[[:space:]]'; then
                return 0
            fi
        fi
        /bin/sleep 0.25
    done
    echo "The network service did not restart with the updated patch"
    return 1
}

if [[ "$1" == "--install" ]]; then
    if ! uses_live_service; then
        exec /bin/zsh "$INSTALLER" --patch "$PATCH_REVISION"
    fi
    BUNDLED="$RESOURCE_DIR/engines/sing-box-1.14.4-ipfeat-$PATCH_REVISION"
    HASH_FILE="$RESOURCE_DIR/engines/sing-box-1.14.4-ipfeat-$PATCH_REVISION.sha256"
    [[ -x "$BUNDLED" && -f "$HASH_FILE" ]] || { echo "Patched sing-box is not bundled"; exit 1; }
    EXPECTED=$(/bin/cat "$HASH_FILE")
    ACTUAL=$(/usr/bin/shasum -a 256 "$BUNDLED" | /usr/bin/awk '{print $1}')
    [[ "$EXPECTED" == "$ACTUAL" ]] || { echo "Patched sing-box checksum mismatch"; exit 1; }
    "$BUNDLED" version | /usr/bin/grep -Fxq "ipFeat patch: 1.14.4-$PATCH_REVISION" || {
        echo "Wrong patched sing-box version"; exit 1
    }
    [[ -f "$USER_CONFIG/sing-box-base.json" && -f "$USER_CONFIG/sing-box-policy.json" ]] || {
        echo "Open ipFeat once to create live configuration"; exit 1
    }
    "$BUNDLED" check -c "$USER_CONFIG/sing-box-base.json" \
        --ipfeat-policy "$USER_CONFIG/sing-box-policy.json"
    CURRENT_BEFORE=""
    PREVIOUS=""
    if [[ -L "$CURRENT" ]]; then
        CURRENT_BEFORE=$(/usr/bin/readlink "$CURRENT")
        if is_patched_engine "$CURRENT_BEFORE"; then
            if [[ -f "$PREVIOUS_FILE" ]]; then
                PREVIOUS=$(/bin/cat "$PREVIOUS_FILE")
            fi
        else
            PREVIOUS="$CURRENT_BEFORE"
        fi
    elif [[ -x "$CURRENT" ]]; then
        /usr/bin/install -d -m 755 "$ENGINES/ipfeat-before-patch"
        /usr/bin/install -o root -g wheel -m 755 "$CURRENT" "$ENGINES/ipfeat-before-patch/sing-box"
        PREVIOUS="$ENGINES/ipfeat-before-patch/sing-box"
    elif [[ -x /opt/homebrew/bin/sing-box ]]; then
        PREVIOUS=/opt/homebrew/bin/sing-box
    elif [[ -x /usr/local/bin/sing-box ]]; then
        PREVIOUS=/usr/local/bin/sing-box
    else
        echo "No official sing-box is available for rollback"; exit 1
    fi
    /usr/bin/install -d -m 755 "${PATCH_TARGET:h}"
    /usr/bin/install -o root -g wheel -m 755 "$BUNDLED" "$PATCH_TARGET.new"
    /bin/mv -f "$PATCH_TARGET.new" "$PATCH_TARGET"
    if [[ -n "$PREVIOUS" && -x "$PREVIOUS" ]]; then
        /bin/echo "$PREVIOUS" > "$PREVIOUS_FILE"
        /bin/chmod 600 "$PREVIOUS_FILE"
    fi
    # Older supervisors launch through "current" and install the old PF rules.
    # Stage both service files with the binary so an update also migrates them.
    service_dir="${ENGINES:h}"
    supervisor="$service_dir/ipfeat-supervisor.sh"
    template="$service_dir/ipfeat-pf-template.conf"
    bootstrap="$service_dir/ipfeat-pf-bootstrap.conf"
    backup=$(/usr/bin/mktemp -d)
    /bin/cp -p "$supervisor" "$backup/supervisor"
    /bin/cp -p "$template" "$backup/template"
    /bin/cp -p "$bootstrap" "$backup/bootstrap"
    restore_update() {
        local result=$?
        if (( result != 0 )); then
            /bin/cp -p "$backup/supervisor" "$supervisor"
            /bin/cp -p "$backup/template" "$template"
            /bin/cp -p "$backup/bootstrap" "$bootstrap"
            switch_current "${CURRENT_BEFORE:-$PREVIOUS}"
            restart_managed_service || true
        fi
        /bin/rm -f "$backup/supervisor" "$backup/template" "$backup/bootstrap"
        /bin/rmdir "$backup"
    }
    trap restore_update EXIT
    /usr/bin/install -o root -g wheel -m 755 "$SCRIPT_DIR/service/ipfeat-supervisor.sh" "$supervisor.new"
    /bin/mv -f "$supervisor.new" "$supervisor"
    /usr/bin/install -o root -g wheel -m 644 "$SCRIPT_DIR/service/com.ipfeat.pf" "$template.new"
    /bin/mv -f "$template.new" "$template"
    /usr/bin/install -o root -g wheel -m 644 "$SCRIPT_DIR/service/com.ipfeat-bootstrap.pf" "$bootstrap.new"
    /bin/mv -f "$bootstrap.new" "$bootstrap"
    switch_current "$PATCH_TARGET"
    restart_managed_service
    echo "ipFeat sing-box patch 1.14.4-$PATCH_REVISION is active"
else
    [[ -f "$PREVIOUS_FILE" ]] || { echo "Previous sing-box path is missing"; exit 1; }
    PREVIOUS=$(/bin/cat "$PREVIOUS_FILE")
    [[ -x "$PREVIOUS" ]] || { echo "Previous sing-box binary is missing: $PREVIOUS"; exit 1; }
    ACTIVE_TARGET=$(/usr/bin/readlink "$CURRENT")
    switch_current "$PREVIOUS"
    if ! /bin/zsh "$INSTALLER" --use-current; then
        switch_current "$ACTIVE_TARGET"
        echo "Official sing-box could not start; patch restored"
        exit 1
    fi
    /bin/rm -f "$PREVIOUS_FILE"
    echo "Official sing-box is active"
fi
