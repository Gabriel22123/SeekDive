#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
. ./release-path.sh
mkdir -p .build
mkdir -p Release
# Pin a signing identity on this Mac, never silently fall back to ad-hoc.
# The project stores only the public certificate fingerprint. Private keys stay in Keychain.
pin=.build/signing-identity
identity="${SEEKDIVE_SIGN_ID:-}"
if [ -s "$pin" ]; then
    previous="$(cat "$pin")"
    if [ -n "$identity" ] && [ "$identity" != "$previous" ]; then
        echo "签名身份与本机记录不符，保留当前应用。" >&2
        exit 1
    fi
    identity="$previous"
fi
if ! [[ "$identity" =~ ^[a-fA-F0-9]{40}$ ]]; then
    echo '请设置 SEEKDIVE_SIGN_ID 为本机代码签名证书的 SHA-1 指纹。保留当前应用。' >&2
    exit 1
fi
bundleID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Info.plist)
requirement="identifier \"$bundleID\" and certificate leaf = H\"$identity\""
verify_identity() {
    codesign --verify --strict -R="$requirement" "$1"
}
designated_requirement() {
    codesign -d -r- "$1" 2>&1 | sed -n '/^designated =>/p'
}
# A replacement with the same designated requirement can still break the
# Keychain ACL of a running app. Check the file itself (device + inode).
ensure_unused() {
    local executable="$1/Contents/MacOS/SeekDive" result status
    if result="$(/usr/sbin/lsof -nP -Fp "$executable" 2>&1)"; then
        echo '正式应用正在运行，保留原程序。退出 SeekDive 后再更新。' >&2
        return 1
    else
        status=$?
    fi
    # An empty result with exit status 1 means no matching open file.
    if [[ "$status" != 1 || -n "$result" || ! -f "$executable" ]]; then
        echo '无法判断正式应用是否正在使用，保留原程序。' >&2
        return 1
    fi
}
# Only a change to the app inputs requires recompiling or re-signing.
receipt=.build/current-app.sha256
fingerprint_app() {
    shasum -a 256 Sources/*.swift CredentialService/* Info.plist "$target/Contents/MacOS/SeekDive" \
        "$target/Contents/XPCServices/$bundleID.credentials.xpc/Contents/MacOS/SeekDiveCredentials"
}
if [ -f "$receipt" ] && [ -x "$bundle/Contents/MacOS/SeekDive" ] &&
   fingerprint_app | cmp -s "$receipt" - &&
   cmp -s Info.plist "$bundle/Contents/Info.plist" &&
   verify_identity "$bundle"; then
    echo "已核验现有应用 $target"
    exit 0
fi
stage="$(mktemp -d "$PWD/.build/compile.XXXXXX")"
cleanup_compile() {
    if [[ "$stage" == "$PWD"/.build/compile.?????? ]] && [ ! -d "$stage/previous-bundle" ]; then
        /bin/rm -rf -- "$stage"
    fi
}
trap cleanup_compile EXIT
next="$stage/$app_name.app"
app="$next/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
cp Info.plist "$app/"
cache="$PWD/.build/credential-service"
bash CredentialService/build.sh "$next" "$bundleID" "$identity" "$cache"
common=(-swift-version 5 -module-cache-path "$PWD/.build/modules")
swiftc "${common[@]}" -O Sources/*.swift "$cache/CredentialIdentity.swift" -o "$app/MacOS/SeekDive"
codesign --force --timestamp=none --sign "$identity" "$next"
verify_identity "$next"
newDR="$(designated_requirement "$next")"
if [ -z "$newDR" ] || [[ "$newDR" == *cdhash* ]]; then
    echo '签名依赖当前构建，发布已取消。' >&2
    exit 1
fi
if [ -d "$bundle" ]; then
    oldDR="$(designated_requirement "$bundle")"
    if [ -n "$oldDR" ] && [ "$newDR" != "$oldDR" ]; then
        echo '代码签名要求已改变，保留当前应用。' >&2
        exit 1
    fi
fi
if [ -d "$bundle" ]; then
    ensure_unused "$bundle"
    mv "$bundle" "$stage/previous-bundle"
    # Catch a launch between checking the original path and moving it.
    if ! ensure_unused "$stage/previous-bundle"; then
        if [ ! -e "$bundle" ]; then mv "$stage/previous-bundle" "$bundle"; fi
        exit 1
    fi
fi
if ! mv "$next" "$bundle"; then
    if [ -d "$stage/previous-bundle" ]; then mv "$stage/previous-bundle" "$bundle"; fi
    exit 1
fi
verify_identity "$bundle"
printf '%s\n' "$identity" > "$pin"
fingerprint_app > "$receipt"
if [ -d "$stage/previous-bundle" ]; then
    /bin/rm -rf -- "$stage/previous-bundle"
fi
echo "已更新 $target"
