set -euo pipefail
umask 077
[[ "$(id -u)" == 0 ]]
if [[ ! -r /etc/os-release ]]; then printf '\nIPFEAT_UNSUPPORTED\n'; exit 1; fi
. /etc/os-release
if [[ "${ID:-}" != debian && "${ID:-}" != ubuntu ]] || ! command -v systemctl >/dev/null ||
   [[ "$(cat /proc/1/comm)" != systemd ]]; then
    printf '\nIPFEAT_UNSUPPORTED\n'
    exit 1
fi
case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) printf '\nIPFEAT_UNSUPPORTED\n'; exit 1 ;;
esac
[[ "$arch" == '@ARCH@' ]]
directory=/etc/ipfeat-server/@INSTANCE@
name=ipfeat-server-@INSTANCE@.service
unit=/etc/systemd/system/$name
exec 9>/run/lock/ipfeat-server-install.lock
flock -w 30 9
if [[ -e "$directory" || -L "$directory" || -e "$unit" || -L "$unit" ]]; then
    printf '\nIPFEAT_EXISTS\n'
    exit 1
fi
work=$(mktemp -d)
made_directory=0
made_unit=0
success=0
cleanup() {
    if [[ "$success" == 0 ]]; then
        if [[ "$made_unit" == 1 ]]; then
            systemctl disable --now "$name" >/dev/null 2>&1 || true
            rm -f -- "$unit"
            systemctl daemon-reload || true
        fi
        if [[ "$made_directory" == 1 ]]; then rm -rf -- "$directory"; fi
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
base64 -d > "$work/server.gz" <<'IPFEAT_BINARY'
@BINARY@
IPFEAT_BINARY
printf '%s  %s\n' '@DIGEST@' "$work/server.gz" | sha256sum -c - >&2
gzip -dc "$work/server.gz" > "$work/ipfeat-server"
chmod 700 "$work/ipfeat-server"
printf '%s' '@CONFIG@' | base64 -d > "$work/config.json"
"$work/ipfeat-server" -config "$work/config.json" -check >&2
mkdir -p -m 700 /etc/ipfeat-server
mkdir -m 700 -- "$directory"
made_directory=1
install -m 600 "$work/config.json" "$directory/config.json"
install -m 700 "$work/ipfeat-server" "$directory/ipfeat-server"
cat > "$work/ipfeat.service" <<'UNIT'
@UNIT@
UNIT
(set -o noclobber; cat "$work/ipfeat.service" > "$unit")
made_unit=1
chmod 644 "$unit"
systemctl daemon-reload
if ! systemctl enable --now "$name" >&2; then
    printf '\nIPFEAT_START_FAILED\n'
    exit 1
fi
if ! systemctl is-active --quiet "$name" || ! systemctl is-enabled --quiet "$name"; then
    printf '\nIPFEAT_START_FAILED\n'
    exit 1
fi
success=1
printf '\nIPFEAT_INSTALL_OK\n'
