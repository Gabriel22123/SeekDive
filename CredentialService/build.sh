#!/bin/bash
set -euo pipefail
app=$1
host=$2
identity=$3
cache=$4
[[ "$host" =~ ^[A-Za-z0-9.-]+$ && "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || exit 64
flags=(-D CREDENTIAL_SERVICE)
test "$host" = "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Info.plist)"
service="$host.credentials"
requirement="identifier \"$service\" and certificate leaf = H\"$identity\""
dest="$app/Contents/XPCServices/$service.xpc"
mkdir -p "$cache" "$app/Contents/XPCServices"
cat > "$cache/CredentialIdentity.swift" <<SWIFT
enum CredentialIdentity {
    static let host="$host"
    static let service="$service"
    static func requirement(_ id:String)->String {
        "identifier \"\\(id)\" and certificate leaf = H\"$identity\""
    }
}
SWIFT
inputs=(Sources/KeyStore.swift Sources/CredentialChannel.swift CredentialService/Service.swift CredentialService/Info.plist CredentialService/build.sh)
hash="$({ shasum -a 256 "${inputs[@]}"; cat "$cache/CredentialIdentity.swift"; echo "release"; } | shasum -a 256 | cut -d' ' -f1)"
artifact="$cache/$hash.xpc"
matches(){
    test -f "$1/Contents/Info.plist" &&
    test "$(/usr/libexec/PlistBuddy -c 'Print :SeekDiveServiceHash' "$1/Contents/Info.plist")" = "$hash" &&
    codesign --verify --strict -R="$requirement" "$1"
}
if ! matches "$artifact"; then
    # A prior signed release remains usable after deleting build caches.
    . ./release-path.sh
    prior="$bundle/Contents/XPCServices/$service.xpc"
    if matches "$prior"; then
        ditto --norsrc "$prior" "$artifact"
    else
        stage="$(mktemp -d "$cache/build.XXXXXX")"
        item="$stage/$service.xpc"
        mkdir -p "$item/Contents/MacOS"
        cp CredentialService/Info.plist "$item/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $service" -c "Add :SeekDiveServiceHash string $hash" "$item/Contents/Info.plist"
        swiftc -swift-version 5 -parse-as-library -O -whole-module-optimization -module-cache-path "$PWD/.build/modules" \
            "${flags[@]}" \
            Sources/KeyStore.swift Sources/CredentialChannel.swift CredentialService/Service.swift "$cache/CredentialIdentity.swift" \
            -o "$item/Contents/MacOS/SeekDiveCredentials"
        codesign --force --timestamp=none --sign "$identity" "$item"
        matches "$item"
        test ! -e "$artifact" || exit 1
        mv "$item" "$artifact"
        rmdir "$stage"
    fi
fi
matches "$artifact"
ditto --norsrc "$artifact" "$dest"
matches "$dest"
