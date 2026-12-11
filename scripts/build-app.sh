#!/bin/zsh
set -euo pipefail

ROOT_DIR="${0:A:h:h}"
APP_DIR="$ROOT_DIR/dist/ipFeat.app"
CONTENTS_DIR="$APP_DIR/Contents"

cd "$ROOT_DIR"
swift build -c release --disable-sandbox --product ipFeat
swift build -c release --disable-sandbox --product ipFeatUpdater

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
cp "$ROOT_DIR/.build/release/ipFeat" "$CONTENTS_DIR/MacOS/ipFeat"
cp "$ROOT_DIR/.build/release/ipFeatUpdater" "$CONTENTS_DIR/MacOS/ipFeatUpdater"
if [[ -n "${IPFEAT_NATIVE_ENGINE:-}" ]]; then
    /usr/bin/install -m 755 "$IPFEAT_NATIVE_ENGINE" "$CONTENTS_DIR/MacOS/ipfeat-engine"
fi
(
    cd "$ROOT_DIR/engine"
    env GOOS=darwin CGO_ENABLED=0 "${IPFEAT_GO:-go}" build -mod=readonly -trimpath \
        -ldflags='-s -w' -o "$CONTENTS_DIR/MacOS/ipfeat-deploy" ./cmd/ipfeat-deploy
)
"$ROOT_DIR/scripts/build-ipfeat-server.sh" "$CONTENTS_DIR/Resources/ipfeat-server"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$CONTENTS_DIR/Resources/AppIcon.icns"
cp "$ROOT_DIR/Resources/StatusIcon.png" "$CONTENTS_DIR/Resources/StatusIcon.png"
for language in ru en zh-Hans; do
    mkdir -p "$CONTENTS_DIR/Resources/$language.lproj"
    cp "$ROOT_DIR/Resources/$language.lproj/Localizable.strings" \
        "$CONTENTS_DIR/Resources/$language.lproj/Localizable.strings"
done
mkdir -p "$CONTENTS_DIR/Resources/scripts"
cp "$ROOT_DIR/scripts/install-network-service.sh" "$CONTENTS_DIR/Resources/scripts/"
cp "$ROOT_DIR/scripts/uninstall-network-service.sh" "$CONTENTS_DIR/Resources/scripts/"
cp "$ROOT_DIR/scripts/switch-system-engine.sh" "$CONTENTS_DIR/Resources/scripts/"
cp "$ROOT_DIR/scripts/install-patched-engine.sh" "$CONTENTS_DIR/Resources/scripts/"
mkdir -p "$CONTENTS_DIR/Resources/scripts/service"
cp -R "$ROOT_DIR/scripts/service/." "$CONTENTS_DIR/Resources/scripts/service/"
chmod +x "$CONTENTS_DIR/Resources/scripts/install-patched-engine.sh"
chmod +x "$CONTENTS_DIR/Resources/scripts/install-network-service.sh" "$CONTENTS_DIR/Resources/scripts/uninstall-network-service.sh"
chmod +x "$CONTENTS_DIR/Resources/scripts/switch-system-engine.sh"
mkdir -p "$CONTENTS_DIR/Resources/engines"
for revision in {7..29}; do
    name="sing-box-1.14.4-ipfeat-$revision"
    patch_binary="$CONTENTS_DIR/Resources/engines/$name"
    if [[ -n "${IPFEAT_PATCHED_BINARIES:-}" ]]; then
        cp "$IPFEAT_PATCHED_BINARIES/$name" "$patch_binary"
    elif [[ "$revision" == 20 && -n "${IPFEAT_PATCHED_BINARY:-}" ]]; then
        cp "$IPFEAT_PATCHED_BINARY" "$patch_binary"
    else
        "$ROOT_DIR/scripts/build-patched-sing-box.sh" "$patch_binary" "$revision"
    fi
    chmod +x "$patch_binary"
    "$patch_binary" version | /usr/bin/grep -Fx "ipFeat patch: 1.14.4-$revision"
    /usr/bin/shasum -a 256 "$patch_binary" | /usr/bin/awk '{print $1}' > "$patch_binary.sha256"
done
chmod +x "$CONTENTS_DIR/MacOS/ipFeat"
chmod +x "$CONTENTS_DIR/MacOS/ipFeatUpdater"

codesign --force --deep --sign - "$APP_DIR"
echo "$APP_DIR"
