#!/bin/zsh
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run with sudo: sudo $0"
    exit 1
fi

SCRIPT_DIR="${0:A:h}"
SERVICE_SOURCE="$SCRIPT_DIR/service"
REQUESTED_VERSION=""
PATCH_REVISION=25
USE_BUNDLED_PATCH=true
if [[ $# -eq 1 && "$1" == "--use-current" ]]; then
    USE_BUNDLED_PATCH=false
elif [[ $# -eq 2 && "$1" == "--patch" && "$2" =~ '^(7|8|9|1[0-9]|2[0-5])$' ]]; then
    PATCH_REVISION="$2"
elif [[ $# -gt 0 ]]; then
    if [[ $# -ne 2 || "$1" != "--version" || ! "$2" =~ '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$' ]]; then
        echo "Usage: sudo $0 [--patch 7..25 | --version X.Y.Z]"
        exit 1
    fi
    REQUESTED_VERSION="$2"
    USE_BUNDLED_PATCH=false
fi
TARGET_USER="${SUDO_USER:-$(/usr/bin/stat -f %Su /dev/console)}"
TARGET_HOME=$(/usr/bin/dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory | /usr/bin/awk '{print $2}')
CONFIG="$TARGET_HOME/Library/Application Support/ipFeat/sing-box.json"
POLICY="$TARGET_HOME/Library/Application Support/ipFeat/engine-policy.json"
SING_BOX=""
PLIST="/Library/LaunchDaemons/com.ipfeat.network.plist"
UPDATER_PLIST="/Library/LaunchDaemons/com.ipfeat.updater.plist"
INSTALL_DIR="/Library/Application Support/ipFeat"
MANAGED_BINARY="$INSTALL_DIR/engines/current"
PATCH_TARGET="$INSTALL_DIR/engines/1.14.4-ipfeat-$PATCH_REVISION/sing-box-1.14.4-ipfeat-$PATCH_REVISION"
PREVIOUS_FILE="$INSTALL_DIR/engines/ipfeat-previous"
BUNDLED_PATCH="$SCRIPT_DIR/../engines/sing-box-1.14.4-ipfeat-$PATCH_REVISION"
BUNDLED_HASH="$BUNDLED_PATCH.sha256"
LEGACY_INSTALL_DIR="/Library/Application Support/IPInformer"
LEGACY_PLIST="/Library/LaunchDaemons/com.ipinformer.network.plist"
LEGACY_UPDATER_PLIST="/Library/LaunchDaemons/com.ipinformer.updater.plist"
UPDATER_SOURCE="$SCRIPT_DIR/../../MacOS/ipFeatUpdater"
if [[ ! -x "$UPDATER_SOURCE" ]]; then
    UPDATER_SOURCE="$SCRIPT_DIR/../dist/ipFeat.app/Contents/MacOS/ipFeatUpdater"
fi

# Copy the previous installation before touching its running service. The old
# directory stays available as a rollback point until the new service is ready.
if [[ -d "$LEGACY_INSTALL_DIR" ]]; then
    /bin/mkdir -p "$INSTALL_DIR"
    for item in "$LEGACY_INSTALL_DIR"/*; do
        [[ -e "$item" || -L "$item" ]] || continue
        target="$INSTALL_DIR/${item:t}"
        [[ -e "$target" || -L "$target" ]] || /usr/bin/ditto "$item" "$target"
    done
fi
if [[ -L "$MANAGED_BINARY" ]]; then
    OLD_TARGET=$(/usr/bin/readlink "$MANAGED_BINARY")
    if [[ "$OLD_TARGET" == "$LEGACY_INSTALL_DIR"/* ]]; then
        NEW_TARGET="$INSTALL_DIR${OLD_TARGET#$LEGACY_INSTALL_DIR}"
        [[ -x "$NEW_TARGET" ]] && /bin/ln -sfn "$NEW_TARGET" "$MANAGED_BINARY"
    fi
fi
if [[ ! -f "$PREVIOUS_FILE" && -f "$INSTALL_DIR/engines/ipinformer-previous" ]]; then
    previous=$(/bin/cat "$INSTALL_DIR/engines/ipinformer-previous")
    if [[ "$previous" == "$LEGACY_INSTALL_DIR"/* ]]; then
        previous="$INSTALL_DIR${previous#$LEGACY_INSTALL_DIR}"
    fi
    /bin/echo "$previous" > "$PREVIOUS_FILE"
    /bin/chmod 600 "$PREVIOUS_FILE"
fi

PATCH_STATE_CHANGED=false
PATCH_STATE_COMMITTED=false
PATCH_CURRENT_BEFORE=""
PATCH_PREVIOUS_FILE_EXISTED=false
PATCH_PREVIOUS_FILE_BEFORE=""

switch_managed_binary() {
    /bin/rm -f "$MANAGED_BINARY.new"
    /bin/ln -s "$1" "$MANAGED_BINARY.new"
    /bin/mv -f "$MANAGED_BINARY.new" "$MANAGED_BINARY"
}

restore_patch_state() {
    if [[ "$PATCH_STATE_CHANGED" == true && "$PATCH_STATE_COMMITTED" != true ]]; then
        if [[ -n "$PATCH_CURRENT_BEFORE" ]]; then
            switch_managed_binary "$PATCH_CURRENT_BEFORE"
        else
            /bin/rm -f "$MANAGED_BINARY"
        fi
        if [[ "$PATCH_PREVIOUS_FILE_EXISTED" == true ]]; then
            /bin/echo "$PATCH_PREVIOUS_FILE_BEFORE" > "$PREVIOUS_FILE"
            /bin/chmod 600 "$PREVIOUS_FILE"
        else
            /bin/rm -f "$PREVIOUS_FILE"
        fi
    fi
}

trap restore_patch_state EXIT

LIVE_POLICY=""
for candidate in /opt/homebrew/bin/sing-box /usr/local/bin/sing-box; do
    if [[ -x "$candidate" ]]; then
        SING_BOX="$candidate"
        break
    fi
done

if [[ "$USE_BUNDLED_PATCH" == true ]]; then
    [[ -x "$BUNDLED_PATCH" && -f "$BUNDLED_HASH" ]] || {
        echo "The selected ipFeat patch is missing from the application bundle."
        exit 1
    }
    EXPECTED_HASH=$(/usr/bin/tr -d '[:space:]' < "$BUNDLED_HASH")
    ACTUAL_HASH=$(/usr/bin/shasum -a 256 "$BUNDLED_PATCH" | /usr/bin/awk '{print $1}')
    [[ "$ACTUAL_HASH" == "$EXPECTED_HASH" ]] || {
        echo "Bundled patched engine checksum mismatch"
        exit 1
    }
    "$BUNDLED_PATCH" version | /usr/bin/grep -Fxq "ipFeat patch: 1.14.4-$PATCH_REVISION" || {
        echo "Wrong bundled patched engine version"
        exit 1
    }

    if [[ -f "$PREVIOUS_FILE" ]]; then
        PATCH_PREVIOUS_FILE_EXISTED=true
        PATCH_PREVIOUS_FILE_BEFORE=$(/bin/cat "$PREVIOUS_FILE")
    fi

    PREVIOUS=""
    if [[ -L "$MANAGED_BINARY" ]]; then
        PATCH_CURRENT_BEFORE=$(/usr/bin/readlink "$MANAGED_BINARY")
        if [[ -x "$PATCH_CURRENT_BEFORE" ]] && \
           "$PATCH_CURRENT_BEFORE" version | /usr/bin/grep -Eq '(ipFeat|IPInformer) patch: 1\.14\.4-'; then
            if [[ -f "$PREVIOUS_FILE" && -x "$(/bin/cat "$PREVIOUS_FILE")" ]]; then
                PREVIOUS=$(/bin/cat "$PREVIOUS_FILE")
            else
                PREVIOUS="$SING_BOX"
            fi
        else
            PREVIOUS="$PATCH_CURRENT_BEFORE"
        fi
    elif [[ -x "$MANAGED_BINARY" ]]; then
        /usr/bin/install -d -m 755 "$INSTALL_DIR/engines/ipfeat-before-patch"
        /usr/bin/install -o root -g wheel -m 755 "$MANAGED_BINARY" \
            "$INSTALL_DIR/engines/ipfeat-before-patch/sing-box"
        PATCH_CURRENT_BEFORE="$INSTALL_DIR/engines/ipfeat-before-patch/sing-box"
        PREVIOUS="$PATCH_CURRENT_BEFORE"
    else
        PREVIOUS="$SING_BOX"
    fi
    CONFIG="$TARGET_HOME/Library/Application Support/ipFeat/sing-box-base.json"
    LIVE_POLICY="$TARGET_HOME/Library/Application Support/ipFeat/sing-box-policy.json"
    [[ -f "$CONFIG" && -f "$LIVE_POLICY" ]] || {
        echo "ipFeat live configuration is missing. Open ipFeat settings and retry."
        exit 1
    }
    "$BUNDLED_PATCH" check -c "$CONFIG" --ipfeat-policy "$LIVE_POLICY"

    PATCH_STATE_CHANGED=true
    /usr/bin/install -d -m 755 "${PATCH_TARGET:h}"
    /usr/bin/install -o root -g wheel -m 755 "$BUNDLED_PATCH" "$PATCH_TARGET.new"
    /bin/mv -f "$PATCH_TARGET.new" "$PATCH_TARGET"
    if [[ -n "$PREVIOUS" && -x "$PREVIOUS" ]]; then
        /bin/echo "$PREVIOUS" > "$PREVIOUS_FILE"
        /bin/chmod 600 "$PREVIOUS_FILE"
    fi
    switch_managed_binary "$PATCH_TARGET"
    SING_BOX="$MANAGED_BINARY"
fi

if [[ -z "$SING_BOX" && -z "$REQUESTED_VERSION" && ! -x "$MANAGED_BINARY" ]]; then
    echo "sing-box not found. Install it first: brew install sing-box"
    exit 1
fi
if [[ ! -f "$CONFIG" ]]; then
    echo "Generated configuration not found: $CONFIG"
    echo "Open ipFeat settings once before installing the service."
    exit 1
fi
if [[ -n "$SING_BOX" ]]; then
    INITIAL_CHECK_ARGS=(-c "$CONFIG")
    if [[ -n "$LIVE_POLICY" ]]; then
        INITIAL_CHECK_ARGS+=(--ipfeat-policy "$LIVE_POLICY")
    fi
    if ! "$SING_BOX" check "${INITIAL_CHECK_ARGS[@]}"; then
        echo "sing-box rejected the configuration. Nothing was installed."
        exit 1
    fi
fi

LOG_DIR="/Library/Logs/ipFeat"
/bin/mkdir -p "$INSTALL_DIR" "$LOG_DIR" /usr/local/bin
if [[ -x "$UPDATER_SOURCE" ]]; then
    /usr/bin/install -o root -g wheel -m 755 "$UPDATER_SOURCE" "$INSTALL_DIR/ipFeatUpdater"
fi
if [[ -n "$REQUESTED_VERSION" && ! -x "$MANAGED_BINARY" && -n "$SING_BOX" ]]; then
    # Preserve the existing Homebrew engine as a root-owned rollback point.
    INSTALLED_VERSION=$("$SING_BOX" version | /usr/bin/head -n 1 | /usr/bin/awk '{print $3}')
    if [[ "$INSTALLED_VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$' ]]; then
        /bin/mkdir -p "$INSTALL_DIR/engines/$INSTALLED_VERSION-imported"
        /usr/bin/install -o root -g wheel -m 755 "$SING_BOX" "$INSTALL_DIR/engines/$INSTALLED_VERSION-imported/sing-box"
        /bin/ln -s "$INSTALL_DIR/engines/$INSTALLED_VERSION-imported/sing-box" "$MANAGED_BINARY"
        /bin/echo "{\"activeVersion\":\"$INSTALLED_VERSION\"}" > "$INSTALL_DIR/engine-status.json"
        /bin/chmod 644 "$INSTALL_DIR/engine-status.json"
        /usr/bin/install -o root -g wheel -m 600 "$CONFIG" "$INSTALL_DIR/engine-active-config.json"
    fi
fi
if [[ -n "$REQUESTED_VERSION" ]]; then
    if [[ ! -x "$INSTALL_DIR/ipFeatUpdater" ]]; then
        echo "ipFeatUpdater is missing from the application bundle."
        exit 1
    fi
    "$INSTALL_DIR/ipFeatUpdater" --config "$CONFIG" --install-version "$REQUESTED_VERSION" --no-restart
fi
if [[ -x "$MANAGED_BINARY" ]]; then
    SING_BOX="$MANAGED_BINARY"
fi
if [[ -n "$SING_BOX" ]] && "$SING_BOX" version | /usr/bin/grep -Fq 'ipFeat patch: 1.14.4-'; then
    CONFIG="$TARGET_HOME/Library/Application Support/ipFeat/sing-box-base.json"
    LIVE_POLICY="$TARGET_HOME/Library/Application Support/ipFeat/sing-box-policy.json"
    if [[ ! -f "$CONFIG" || ! -f "$LIVE_POLICY" ]]; then
        echo "ipFeat live configuration is missing. Open ipFeat settings and retry."
        exit 1
    fi
fi
CHECK_ARGS=(-c "$CONFIG")
if [[ -n "$LIVE_POLICY" ]]; then
    CHECK_ARGS+=(--ipfeat-policy "$LIVE_POLICY")
fi
if [[ -z "$SING_BOX" ]] || ! "$SING_BOX" check "${CHECK_ARGS[@]}"; then
    echo "The selected sing-box version rejected the configuration."
    exit 1
fi

PF_MAIN="/etc/pf.conf"
PF_ANCHOR="/etc/pf.anchors/com.ipfeat"
PF_TEMPLATE="$INSTALL_DIR/ipfeat-pf-template.conf"
PF_BOOTSTRAP="$INSTALL_DIR/ipfeat-pf-bootstrap.conf"
TUN_STATE="$INSTALL_DIR/tun-interface"
PF_SNAPSHOT=$(/usr/bin/mktemp)
/bin/cp "$PF_MAIN" "$PF_SNAPSHOT"
PF_ANCHOR_SNAPSHOT=$(/usr/bin/mktemp)
PF_ANCHOR_EXISTED=false
if [[ -f "$PF_ANCHOR" ]]; then
    /bin/cp "$PF_ANCHOR" "$PF_ANCHOR_SNAPSHOT"
    PF_ANCHOR_EXISTED=true
fi
PLIST_SNAPSHOT=$(/usr/bin/mktemp)
PLIST_EXISTED=false
if [[ -f "$PLIST" ]]; then
    /bin/cp "$PLIST" "$PLIST_SNAPSHOT"
    PLIST_EXISTED=true
fi
SERVICE_SNAPSHOT=$(/usr/bin/mktemp -d)
for service_file in "$INSTALL_DIR/ipfeat-supervisor.sh" "$PF_TEMPLATE" "$PF_BOOTSTRAP" "$UPDATER_PLIST"; do
    if [[ -f "$service_file" ]]; then
        /bin/cp -p "$service_file" "$SERVICE_SNAPSHOT/${service_file:t}"
    fi
done
UPDATER_STOPPED=false
UPDATER_WAS_LOADED=false
if /bin/launchctl print system/com.ipfeat.updater >/dev/null 2>&1; then
    UPDATER_WAS_LOADED=true
fi
OLD_SERVICE_STOPPED=false
CURRENT_SERVICE_STOPPED=false
MIGRATION_COMMITTED=false
restore_on_failure() {
    if [[ "$MIGRATION_COMMITTED" != true ]]; then
        if [[ "$CURRENT_SERVICE_STOPPED" == true ]]; then
            /bin/launchctl bootout system "$PLIST" 2>/dev/null || true
        fi
        if [[ "$UPDATER_STOPPED" == true ]]; then
            /bin/launchctl bootout system "$UPDATER_PLIST" 2>/dev/null || true
        fi
        local service_file
        for service_file in "$INSTALL_DIR/ipfeat-supervisor.sh" "$PF_TEMPLATE" "$PF_BOOTSTRAP" "$UPDATER_PLIST"; do
            if [[ -f "$SERVICE_SNAPSHOT/${service_file:t}" ]]; then
                /bin/cp -p "$SERVICE_SNAPSHOT/${service_file:t}" "$service_file" 2>/dev/null || true
            else
                /bin/rm -f "$service_file"
            fi
        done
        if [[ "$UPDATER_STOPPED" == true && "$UPDATER_WAS_LOADED" == true ]]; then
            /bin/launchctl bootstrap system "$UPDATER_PLIST" 2>/dev/null || true
        fi
        if [[ "$PLIST_EXISTED" == true ]]; then
            /bin/cp "$PLIST_SNAPSHOT" "$PLIST" 2>/dev/null || true
        else
            /bin/rm -f "$PLIST"
        fi
        if [[ "$PF_ANCHOR_EXISTED" == true ]]; then
            /bin/cp "$PF_ANCHOR_SNAPSHOT" "$PF_ANCHOR" 2>/dev/null || true
        else
            /bin/rm -f "$PF_ANCHOR"
        fi
        /bin/cp "$PF_SNAPSHOT" "$PF_MAIN" 2>/dev/null || true
        /sbin/pfctl -f "$PF_MAIN" >/dev/null 2>&1 || true
        restore_patch_state
        if [[ "$CURRENT_SERVICE_STOPPED" == true && "$PLIST_EXISTED" == true ]]; then
            /bin/launchctl bootstrap system "$PLIST" 2>/dev/null || true
        fi
        if [[ "$OLD_SERVICE_STOPPED" == true ]]; then
            /bin/launchctl bootstrap system "$LEGACY_PLIST" 2>/dev/null || true
            /bin/launchctl bootstrap system "$LEGACY_UPDATER_PLIST" 2>/dev/null || true
            echo "The prior IP Informer service was restored." >&2
        fi
    fi
    /bin/rm -f "$PF_SNAPSHOT" "$PF_ANCHOR_SNAPSHOT" "$PLIST_SNAPSHOT"
    /bin/rm -rf "$SERVICE_SNAPSHOT"
}
trap restore_on_failure EXIT

/usr/bin/install -o root -g wheel -m 755 "$SERVICE_SOURCE/ipfeat-supervisor.sh" "$INSTALL_DIR/ipfeat-supervisor.sh"
/usr/bin/install -o root -g wheel -m 755 "$SERVICE_SOURCE/ipfeat-recover.sh" /usr/local/bin/ipfeat-recover
/usr/bin/install -o root -g wheel -m 644 "$SERVICE_SOURCE/com.ipfeat.pf" "$PF_TEMPLATE"
/usr/bin/install -o root -g wheel -m 644 "$SERVICE_SOURCE/com.ipfeat-bootstrap.pf" "$PF_BOOTSTRAP"
/usr/bin/install -o root -g wheel -m 644 "$PF_BOOTSTRAP" "$PF_ANCHOR"
/bin/rm -f "$TUN_STATE" "$TUN_STATE.new"

TEMP_PLIST=$(/usr/bin/mktemp)
/usr/bin/sed -e "s|__SING_BOX__|$SING_BOX|g" -e "s|__CONFIG__|$CONFIG|g" \
    -e "s|__LIVE_POLICY__|$LIVE_POLICY|g" \
    "$SERVICE_SOURCE/com.ipfeat.network.plist" > "$TEMP_PLIST"
/usr/bin/plutil -lint "$TEMP_PLIST"
/usr/bin/install -o root -g wheel -m 644 "$TEMP_PLIST" "$PLIST"
/bin/rm -f "$TEMP_PLIST"

if [[ -x "$INSTALL_DIR/ipFeatUpdater" ]]; then
    TEMP_UPDATER_PLIST=$(/usr/bin/mktemp)
    /usr/bin/sed -e "s|__CONFIG__|$CONFIG|g" -e "s|__POLICY__|$POLICY|g" \
        "$SERVICE_SOURCE/com.ipfeat.updater.plist" > "$TEMP_UPDATER_PLIST"
    /usr/bin/plutil -lint "$TEMP_UPDATER_PLIST"
    /usr/bin/install -o root -g wheel -m 644 "$TEMP_UPDATER_PLIST" "$UPDATER_PLIST"
    /bin/rm -f "$TEMP_UPDATER_PLIST"
fi

ANCHOR_DECL='anchor "com.ipfeat"'
ANCHOR_LOAD='load anchor "com.ipfeat" from "/etc/pf.anchors/com.ipfeat"'
TEMP_PF=$(/usr/bin/mktemp)
/usr/bin/sed -e '/^anchor "com.ipinformer"$/d' \
    -e '/^load anchor "com.ipinformer" from "\/etc\/pf.anchors\/com.ipinformer"$/d' \
    "$PF_MAIN" > "$TEMP_PF"
if ! /usr/bin/grep -q 'anchor "com.ipfeat"' "$TEMP_PF"; then
    echo "$ANCHOR_DECL" >> "$TEMP_PF"
    echo "$ANCHOR_LOAD" >> "$TEMP_PF"
fi
/sbin/pfctl -nf "$TEMP_PF"
/bin/cp "$TEMP_PF" "$PF_MAIN"
/bin/rm -f "$TEMP_PF"

# A single TUN owner is mandatory. Stop the previous installation only after
# validating the new configuration, installing its files and staging PF.
/bin/launchctl bootout system "$PLIST" 2>/dev/null || true
CURRENT_SERVICE_STOPPED=true
if [[ -f "$LEGACY_PLIST" ]]; then
    /bin/launchctl bootout system "$LEGACY_UPDATER_PLIST" 2>/dev/null || true
    /bin/launchctl bootout system "$LEGACY_PLIST" 2>/dev/null || true
    OLD_SERVICE_STOPPED=true
fi
for _ in {1..20}; do
    /usr/bin/pgrep -x sing-box >/dev/null 2>&1 || break
    /bin/sleep 0.2
done
EXTERNAL_PIDS=$(/usr/bin/pgrep -x sing-box 2>/dev/null || true)
if [[ -n "$EXTERNAL_PIDS" ]]; then
    echo "Another sing-box instance is running (PID: $EXTERNAL_PIDS)."
    exit 1
fi
/sbin/pfctl -f "$PF_MAIN"
/sbin/pfctl -E 2>/dev/null || true
/bin/launchctl bootstrap system "$PLIST"
if [[ -f "$UPDATER_PLIST" ]]; then
    /bin/launchctl bootout system "$UPDATER_PLIST" 2>/dev/null || true
    UPDATER_STOPPED=true
    /bin/launchctl bootstrap system "$UPDATER_PLIST"
fi

TUN_READY=false
TUN_INTERFACE=""
for _ in {1..80}; do
    if [[ -f "$TUN_STATE" ]]; then
        candidate=$(/usr/bin/tr -d '[:space:]' < "$TUN_STATE")
        if [[ "$candidate" =~ '^utun[0-9]+$' ]] && \
           /sbin/ifconfig "$candidate" 2>/dev/null | \
               /usr/bin/grep -Eq '^[[:space:]]*inet 172\.19\.0\.1[[:space:]]'; then
            TUN_INTERFACE="$candidate"
            TUN_READY=true
            break
        fi
    fi
    /bin/sleep 0.25
done
if [[ "$TUN_READY" != true ]]; then
    echo "sing-box did not expose a managed TUN; the previous service will be restored if present."
    echo "See $LOG_DIR/network.log"
    exit 1
fi

MIGRATION_COMMITTED=true
PATCH_STATE_COMMITTED=true
echo "Managed TUN: $TUN_INTERFACE"
if [[ "$OLD_SERVICE_STOPPED" == true ]]; then
    /sbin/pfctl -a com.ipinformer -F all 2>/dev/null || true
    /bin/rm -f "$LEGACY_PLIST" "$LEGACY_UPDATER_PLIST" /usr/local/bin/ipinformer-recover
    echo "Previous IP Informer service migrated to ipFeat. Old support files were retained as a backup."
fi

echo "ipFeat network service installed."
echo "Emergency recovery: sudo ipfeat-recover"
