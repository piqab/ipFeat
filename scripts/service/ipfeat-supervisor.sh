#!/bin/zsh
set -u

SING_BOX="${1:-/opt/homebrew/bin/sing-box}"
CONFIG="${2:-}"
LIVE_POLICY="${3:-}"
LOG_TAG="ipFeatNetwork"
CHILD_PID=""
BASE_DIR="/Library/Application Support/ipFeat"
PF_NAME="com.ipfeat"
PF_ANCHOR="/etc/pf.anchors/com.ipfeat"
PF_TEMPLATE="$BASE_DIR/ipfeat-pf-template.conf"
PF_BOOTSTRAP="$BASE_DIR/ipfeat-pf-bootstrap.conf"
TUN_STATE="$BASE_DIR/tun-interface"
NATIVE_DIR="$BASE_DIR/native-engine"
NATIVE_REQUEST="$NATIVE_DIR/selection"
NATIVE_PROFILE="$NATIVE_DIR/profile.json"
NATIVE_BINARY="$NATIVE_DIR/ipfeat-engine"
NATIVE_READY="$NATIVE_DIR/ready"
NATIVE_POLICY_ACK="$BASE_DIR/native-policy-applied"

log_message() {
    /usr/bin/logger -t "$LOG_TAG" -- "$1"
    printf '%s %s %s: %s\n' "$(/bin/date '+%Y-%m-%dT%H:%M:%S%z')" "${2:-INFO}" "$LOG_TAG" "$1" >&2
}

install_anchor() {
    local source="$1"
    local temporary output
    temporary=$(/usr/bin/mktemp)
    /bin/cp "$source" "$temporary" || { /bin/rm -f "$temporary"; return 1; }
    if ! output=$(/sbin/pfctl -a "$PF_NAME" -nf "$temporary" 2>&1); then
        log_message "PF configuration rejected: $output" ERROR
        /bin/rm -f "$temporary"
        return 1
    fi
    /usr/bin/install -o root -g wheel -m 644 "$temporary" "$PF_ANCHOR" || {
        /bin/rm -f "$temporary"
        return 1
    }
    /bin/rm -f "$temporary"
    if ! output=$(/sbin/pfctl -a "$PF_NAME" -f "$PF_ANCHOR" 2>&1); then
        log_message "PF activation failed: $output" ERROR
        return 1
    fi
}

activate_bootstrap() {
    /bin/rm -f "$TUN_STATE" "$TUN_STATE.new"
    [[ ! -d "$NATIVE_DIR" ]] || /bin/rm -f "$NATIVE_READY" "$NATIVE_POLICY_ACK"
    [[ -f "$PF_BOOTSTRAP" ]] && install_anchor "$PF_BOOTSTRAP"
}

native_configuration_matches() {
    [[ -s "$NATIVE_REQUEST" && -r "$CONFIG" && -n "$LIVE_POLICY" && -r "$LIVE_POLICY" ]] || return 1
    local expected actual
    expected=$(/usr/bin/head -n 1 "$NATIVE_REQUEST") || return 1
    actual=$(/usr/bin/shasum -a 256 "$CONFIG" | /usr/bin/awk '{print $1}') || return 1
    [[ -n "$actual" && "$actual" == "$expected" ]]
}

fall_back_to_sing_box() {
    /bin/rm -f "$NATIVE_REQUEST"
    log_message "$1; falling back to sing-box" ERROR
}

managed_tuns() {
    local interface details
    for interface in $(/sbin/ifconfig -l 2>/dev/null); do
        [[ "$interface" =~ '^utun[0-9]+$' ]] || continue
        details=$(/sbin/ifconfig "$interface" 2>/dev/null) || continue
        /bin/echo "$details" | /usr/bin/grep -Eq '^[[:space:]]*inet 172\.19\.0\.1[[:space:]]' || continue
        /bin/echo "$interface"
    done
}

discover_managed_tun() {
    local before="$1"
    local candidate selected="" count=0
    for candidate in ${(@f)$(managed_tuns)}; do
        if [[ -z "$before" ]] || ! /bin/echo "$before" | /usr/bin/grep -Fxq "$candidate"; then
            selected="$candidate"
            (( count++ ))
        fi
    done
    (( count == 1 )) || return 1
    /bin/echo "$selected"
}

configure_tun_anchor() {
    local interface="$1"
    local rendered
    [[ "$interface" =~ '^utun[0-9]+$' && -f "$PF_TEMPLATE" ]] || return 1
    rendered=$(/usr/bin/mktemp)
    /usr/bin/sed "s/__TUN_INTERFACE__/$interface/g" "$PF_TEMPLATE" > "$rendered" || {
        /bin/rm -f "$rendered"
        return 1
    }
    if /usr/bin/grep -q '__TUN_INTERFACE__' "$rendered" || ! install_anchor "$rendered"; then
        /bin/rm -f "$rendered"
        return 1
    fi
    /bin/rm -f "$rendered"
    /bin/echo "$interface" > "$TUN_STATE.new"
    /bin/chmod 644 "$TUN_STATE.new"
    /bin/mv -f "$TUN_STATE.new" "$TUN_STATE"
}

stop_child() {
    activate_bootstrap >/dev/null 2>&1 || true
    if [[ -n "$CHILD_PID" ]] && /bin/kill -0 "$CHILD_PID" 2>/dev/null; then
        /bin/kill -TERM "$CHILD_PID" 2>/dev/null || true
        wait "$CHILD_PID" 2>/dev/null || true
    fi
}

trap 'stop_child; exit 0' TERM INT

while true; do
    if [[ ! -x "$SING_BOX" ]]; then
        log_message "sing-box executable not found: $SING_BOX"
        /bin/sleep 5
        continue
    fi
    if [[ -z "$CONFIG" || ! -f "$CONFIG" ]]; then
        log_message "configuration not found: $CONFIG"
        /bin/sleep 3
        continue
    fi
    ARGS=(-c "$CONFIG")
    if [[ -n "$LIVE_POLICY" ]]; then
        ARGS+=(--ipfeat-policy "$LIVE_POLICY")
    fi
    NATIVE=false
    if [[ -f "$NATIVE_REQUEST" ]]; then
        if native_configuration_matches && [[ -x "$NATIVE_BINARY" ]] &&
           "$NATIVE_BINARY" tunnel -profile "$NATIVE_PROFILE" -policy "$LIVE_POLICY" -check; then
            NATIVE=true
        else
            fall_back_to_sing_box "Native engine profile no longer matches the checked configuration"
        fi
    fi
    if [[ "$NATIVE" == false ]] && ! CHECK_OUTPUT=$("$SING_BOX" check "${ARGS[@]}" 2>&1); then
        log_message "configuration check failed; sing-box was not started: $CHECK_OUTPUT" ERROR
        /bin/sleep 3
        continue
    fi

    if ! activate_bootstrap; then
        [[ "$NATIVE" == false ]] || fall_back_to_sing_box "Native engine could not activate bootstrap PF rules"
        log_message "could not activate bootstrap PF rules; refusing to start the network engine"
        /bin/sleep 3
        continue
    fi
    TUNS_BEFORE=$(managed_tuns)

    LAST_HASH=$(/usr/bin/shasum -a 256 "$CONFIG" | /usr/bin/awk '{print $1}')
    ENGINE_BINARY="${SING_BOX:A}"
    if [[ "$NATIVE" == true ]]; then
        ENGINE_BINARY="$NATIVE_BINARY"
        ARGS=(tunnel -profile "$NATIVE_PROFILE" -policy "$LIVE_POLICY" -policy-ack "$NATIVE_POLICY_ACK" -ready "$NATIVE_READY")
    else
        ARGS=(run "${ARGS[@]}")
    fi
    log_message "starting $ENGINE_BINARY"
    if [[ -n "$LIVE_POLICY" ]]; then
        export IPFEAT_TRAFFIC_PATH="${LIVE_POLICY:h}/traffic-stats.json"
    else
        unset IPFEAT_TRAFFIC_PATH
    fi
    "$ENGINE_BINARY" "${ARGS[@]}" &
    CHILD_PID=$!

    TUN_INTERFACE=""
    START_ATTEMPTS=40
    [[ "$NATIVE" == false ]] || START_ATTEMPTS=80
    for (( attempt=0; attempt<START_ATTEMPTS; attempt++ )); do
        /bin/kill -0 "$CHILD_PID" 2>/dev/null || break
        if [[ "$NATIVE" == true && "$(/bin/cat "$NATIVE_READY" 2>/dev/null)" != "$CHILD_PID" ]]; then
            /bin/sleep 0.25
            continue
        fi
        if discovered=$(discover_managed_tun "$TUNS_BEFORE"); then
            TUN_INTERFACE="$discovered"
            break
        fi
        /bin/sleep 0.25
    done
    if [[ -z "$TUN_INTERFACE" ]] || ! configure_tun_anchor "$TUN_INTERFACE"; then
        [[ "$NATIVE" == false ]] || fall_back_to_sing_box "Native engine failed to bring up its TUN"
        log_message "managed TUN discovery or PF activation failed; restarting sing-box"
        activate_bootstrap >/dev/null 2>&1 || true
        /bin/kill -TERM "$CHILD_PID" 2>/dev/null || true
        wait "$CHILD_PID" 2>/dev/null || true
        CHILD_PID=""
        /bin/sleep 1
        continue
    fi
    log_message "managed TUN ready: $TUN_INTERFACE"

    while /bin/kill -0 "$CHILD_PID" 2>/dev/null; do
        /bin/sleep 2
        if [[ "$NATIVE" == true ]] && ! native_configuration_matches; then
            fall_back_to_sing_box "The system engine selection or routing settings changed"
            stop_child
            break
        fi
        if discovered=$(discover_managed_tun "$TUNS_BEFORE"); then
            if [[ "$discovered" != "$TUN_INTERFACE" ]]; then
                if configure_tun_anchor "$discovered"; then
                    TUN_INTERFACE="$discovered"
                    log_message "managed TUN changed: $TUN_INTERFACE"
                else
                    activate_bootstrap >/dev/null 2>&1 || true
                    log_message "could not update PF for the changed managed TUN; restarting sing-box"
                    /bin/kill -TERM "$CHILD_PID" 2>/dev/null || true
                    break
                fi
            fi
        else
            activate_bootstrap >/dev/null 2>&1 || true
            log_message "managed TUN unavailable or ambiguous; restarting sing-box"
            /bin/kill -TERM "$CHILD_PID" 2>/dev/null || true
            break
        fi
        [[ "$NATIVE" == false && -f "$CONFIG" ]] || continue
        CURRENT_HASH=$(/usr/bin/shasum -a 256 "$CONFIG" | /usr/bin/awk '{print $1}')
        if [[ "$CURRENT_HASH" != "$LAST_HASH" ]]; then
            if CHECK_OUTPUT=$("$SING_BOX" check "${ARGS[@]:1}" 2>&1); then
                log_message "restarting sing-box with checked configuration"
                activate_bootstrap >/dev/null 2>&1 || true
                /bin/kill -TERM "$CHILD_PID" 2>/dev/null || true
                break
            else
                log_message "new configuration rejected; keeping previous configuration: $CHECK_OUTPUT" ERROR
            fi
        fi
    done

    wait "$CHILD_PID" 2>/dev/null || true
    CHILD_PID=""
    if [[ "$NATIVE" == true && -f "$NATIVE_REQUEST" ]]; then
        fall_back_to_sing_box "Native engine stopped"
    fi
    activate_bootstrap >/dev/null 2>&1 || true
    log_message "sing-box stopped; restarting with bootstrap PF rules"
    /bin/sleep 1
done
