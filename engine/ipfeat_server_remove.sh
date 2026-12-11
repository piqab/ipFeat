set -euo pipefail
[[ "$(id -u)" == 0 ]]
directory=/etc/ipfeat-server/@INSTANCE@
name=ipfeat-server-@INSTANCE@.service
unit=/etc/systemd/system/$name
exec 9>/run/lock/ipfeat-server-install.lock
flock -w 30 9
if [[ ! -e "$unit" && ! -L "$unit" && ! -e "$directory" && ! -L "$directory" ]]; then
    systemctl daemon-reload >&2
    printf '\nIPFEAT_REMOVE_OK\n'
    exit 0
fi
refuse() { printf '\nIPFEAT_REMOVE_REFUSED\n'; exit 1; }
[[ -f "$unit" && ! -L "$unit" && ! -L /etc/ipfeat-server && ! -L "$directory" ]] || refuse
cmp -s -- "$unit" - <<'IPFEAT_UNIT' || refuse
@UNIT@
IPFEAT_UNIT
fragment=$(systemctl show --property=FragmentPath --value "$name") || refuse
dropins=$(systemctl show --property=DropInPaths --value "$name") || refuse
[[ "$fragment" == "$unit" && -z "$dropins" ]] || refuse
if [[ -d "$directory" ]]; then
    shopt -s dotglob nullglob
    for file in "$directory"/*; do
        [[ "$file" == "$directory/ipfeat-server" || "$file" == "$directory/config.json" ]] || refuse
        [[ -f "$file" && ! -L "$file" ]] || refuse
    done
elif [[ -e "$directory" ]]; then
    refuse
fi
systemctl disable --now "$name" >&2
if [[ -d "$directory" ]]; then
    rm -f -- "$directory/ipfeat-server" "$directory/config.json"
    rmdir -- "$directory"
fi
rm -- "$unit"
systemctl daemon-reload >&2
printf '\nIPFEAT_REMOVE_OK\n'
