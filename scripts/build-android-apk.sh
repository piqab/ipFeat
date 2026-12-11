#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
android_sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
android_ndk="${IPFEAT_ANDROID_NDK:-$android_sdk/ndk/28.0.12674087}"
build_tools="$android_sdk/build-tools/35.0.0"
output="${1:-$root/dist/ipFeat-Android.apk}"
go_binary="${IPFEAT_GO:-go}"
gradle_binary="${IPFEAT_GRADLE:-gradle}"
export ANDROID_HOME="$android_sdk"

if [[ -z "${JAVA_HOME:-}" && -x /usr/libexec/java_home ]]; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
fi
java_bin="${JAVA_HOME:+$JAVA_HOME/bin/}"

if [[ ! -d "$android_ndk/toolchains/llvm/prebuilt" || ! -f "$android_sdk/platforms/android-35/android.jar" ]]; then
    echo "Install Android platform 35 and NDK 28.0.12674087 before building ipFeat." >&2
    exit 1
fi
clang="$(find "$android_ndk/toolchains/llvm/prebuilt" -name 'aarch64-linux-android29-clang' -print -quit)"
if [[ -z "$clang" || ! -x "$build_tools/apksigner" || ! -x "$build_tools/zipalign" ]]; then
    echo "Install Android build-tools 35.0.0 and the ARM64 NDK compiler." >&2
    exit 1
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/ipfeat-android.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/generated/jniLibs/arm64-v8a" "$stage/generated/res/drawable-nodpi" "$(dirname "$output")"
(
    cd "$root/engine"
    env GOOS=android GOARCH=arm64 CGO_ENABLED=1 CC="$clang" \
        "$go_binary" build -mod=readonly -trimpath -buildmode=c-shared -ldflags='-s -w' \
        -tags with_gvisor,with_utls,with_quic -o "$stage/generated/jniLibs/arm64-v8a/libipfeat.so" ./cmd/ipfeat-android
)
"$root/scripts/build-ipfeat-server.sh" "$stage/server-archives"
mkdir -p "$stage/generated/assets"
for arch in amd64 arm64; do
    cp "$stage/server-archives/ipfeat-server-linux-$arch.gz" "$stage/generated/assets/ipfeat-server-linux-$arch.gz.bin"
done
cp "$root/Resources/StatusIcon.png" "$stage/generated/res/drawable-nodpi/ipfeat_icon.png"

"$gradle_binary" --no-daemon --project-dir "$root/android" \
    "-PipfeatGenerated=$stage/generated" "-PipfeatBuildDir=$stage/gradle-output" assembleRelease

"$build_tools/zipalign" -P 16 -f 4 "$stage/gradle-output/outputs/apk/release/ipfeat-android-release-unsigned.apk" "$stage/aligned.apk"

key="${IPFEAT_ANDROID_DEBUG_KEYSTORE:-$root/android/.build/debug.keystore}"
if [[ ! -f "$key" ]]; then
    mkdir -p "$(dirname "$key")"
    (
        umask 077
        "${java_bin}keytool" -genkeypair -keystore "$key" -storepass android -alias ipfeat-debug \
            -keypass android -dname 'CN=ipFeat Local Android Build' -keyalg RSA -keysize 2048 -validity 10000
    )
fi
"$build_tools/apksigner" sign --ks "$key" --ks-pass pass:android --ks-key-alias ipfeat-debug \
    --key-pass pass:android --out "$stage/signed.apk" "$stage/aligned.apk"
"$build_tools/apksigner" verify "$stage/signed.apk"
for arch in amd64 arm64; do
    unzip -p "$stage/signed.apk" "assets/ipfeat-server-linux-$arch.gz.bin" | gzip -t
done
install -m 644 "$stage/signed.apk" "$output"
printf '%s\n' "$output"
