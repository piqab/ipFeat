#!/bin/zsh
set -euo pipefail
umask 077

[[ $EUID == 0 ]] || { echo "The network service requires administrator approval."; exit 1; }
[[ $# -ge 1 ]] || exit 2
mode="$1"
base="/Library/Application Support/ipFeat"
native="$base/native-engine"
selection="$native/selection"
ready="$native/ready"
plist="/Library/LaunchDaemons/com.ipfeat.network.plist"
service="system/com.ipfeat.network"
resources="${0:A:h}"
token=""
stage=""

[[ -f "$plist" && -x "$base/ipfeat-supervisor.sh" ]] || {
    echo "Install the ipFeat network service before switching engines."
    exit 1
}
/bin/launchctl print "$service" >/dev/null
[[ ! -L "$native" ]] || exit 1
/usr/bin/install -d -o root -g wheel -m 700 "$native"
if ! /bin/mkdir "$native/switch-lock"; then
    echo "A network engine switch is already in progress."
    exit 1
fi
cleanup() {
    [[ -z "$stage" ]] || /bin/rm -rf "$stage"
    /bin/rmdir "$native/switch-lock"
}
trap cleanup EXIT

restart_supervisor() {
    if ! /bin/launchctl kill SIGTERM "$service" 2>/dev/null; then
        /bin/launchctl kickstart "$service"
    fi
}

matches_fingerprint() {
    local hashes
    hashes=$(/usr/bin/shasum -a 256 "$config" "$policy" | /usr/bin/awk '{print $1}') || return 1
    [[ "$hashes" == "$token" ]]
}

case "$mode" in
    sing-box)
        [[ $# == 1 ]] || exit 2
        if [[ -f "$selection" || -f "$ready" ]]; then
            /bin/rm -f "$selection"
            restart_supervisor
        fi
        for _ in {1..100}; do
            if [[ -s "$base/tun-interface" && ! -e "$ready" ]]; then
                /bin/rm -f "$native/profile.json"
                echo "Sing-box is active."
                exit 0
            fi
            /bin/sleep 0.25
        done
        echo "Sing-box was selected, but its TUN has not yet reported readiness."
        exit 1
        ;;
    ipfeat)
        [[ $# == 4 && "$3" =~ '^[0-9a-f]{64}$' && "$4" =~ '^[0-9a-f]{64}$' ]] || exit 2
        [[ ! -f "$selection" && ! -f "$ready" ]] || { echo "The native engine is already selected."; exit 1; }
        config=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$plist")
        policy=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:3' "$plist")
        [[ -s "$config" && -s "$policy" && -s "$base/tun-interface" ]] || {
            echo "The installed sing-box service must be running with its live policy."
            exit 1
        }
        token="$3"$'\n'"$4"
        matches_fingerprint || { echo "Routing configuration changed. Retry the switch."; exit 1; }
        stage=$(/usr/bin/mktemp -d "$native/stage.XXXXXX")
        /usr/bin/install -o root -g wheel -m 755 "$resources/../../MacOS/ipfeat-engine" "$stage/ipfeat-engine"
        /usr/bin/install -o root -g wheel -m 600 "$2" "$stage/profile.json"
        /usr/bin/install -o root -g wheel -m 755 "$resources/service/ipfeat-supervisor.sh" "$stage/supervisor"
        /bin/zsh -n "$stage/supervisor"
        "$stage/ipfeat-engine" tunnel -profile "$stage/profile.json" -policy "$policy" -check -check-dns
        matches_fingerprint || { echo "Routing configuration changed. Retry the switch."; exit 1; }
        /bin/mv -f "$stage/ipfeat-engine" "$native/ipfeat-engine"
        /bin/mv -f "$stage/profile.json" "$native/profile.json"
        /bin/mv -f "$stage/supervisor" "$base/ipfeat-supervisor.sh"
        print -r -- "$token" > "$stage/selection"
        /bin/mv -f "$stage/selection" "$selection"
        if restart_supervisor; then
            for _ in {1..112}; do
                if [[ -s "$ready" && -s "$base/tun-interface" && -f "$selection" ]]; then
                    child=$(/bin/cat "$ready")
                    if [[ "$child" =~ '^[1-9][0-9]*$' ]] && /bin/kill -0 "$child" 2>/dev/null; then
                        echo "The ipFeat system engine is active."
                        exit 0
                    fi
                fi
                [[ -f "$selection" ]] || break
                /bin/sleep 0.25
            done
        fi
        /bin/rm -f "$selection"
        if [[ -e "$ready" ]]; then restart_supervisor || true; fi
        for _ in {1..100}; do
            if [[ ! -e "$ready" && -s "$base/tun-interface" ]]; then
                /bin/rm -f "$native/profile.json"
                echo "The ipFeat system engine failed its startup check. Sing-box is active."
                exit 1
            fi
            /bin/sleep 0.25
        done
        echo "The native engine failed its startup check. Sing-box was selected and is restarting."
        exit 1
        ;;
    *) exit 2 ;;
esac
