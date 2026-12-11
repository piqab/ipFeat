#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "${1:?Pass an output directory}"
output="$(cd "$1" && pwd)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/ipfeat-server.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
cd "$root/engine"

for arch in amd64 arm64; do
    env GOOS=linux GOARCH="$arch" CGO_ENABLED=0 "${IPFEAT_GO:-go}" build -mod=readonly \
        -trimpath -ldflags='-s -w' -tags with_quic -o "$stage/ipfeat-server-$arch" ./cmd/ipfeat-server
    gzip -n -c "$stage/ipfeat-server-$arch" > "$stage/ipfeat-server-linux-$arch.gz"
    install -m 644 "$stage/ipfeat-server-linux-$arch.gz" "$output/"
done
