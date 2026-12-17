#!/bin/bash
# Static checks only. No signing, prompts, app execution or network calls.
set -euo pipefail
cd "$(dirname "$0")"
for script in build.sh release-path.sh CredentialService/build.sh; do /bin/bash -n "$script"; done
plutil -lint Info.plist CredentialService/Info.plist
work="$(mktemp -d "$PWD/.check.XXXXXX")"
cleanup() {
    if [[ "$work" == "$PWD"/.check.?????? ]]; then
        /bin/rm -rf -- "$work"
    fi
}
trap cleanup EXIT
# The release build generates its own identity from the signing certificate.
# This stub is only ever passed to swiftc -typecheck.
cat > "$work/CredentialIdentity.swift" <<'SWIFT'
enum CredentialIdentity {
    static let host="org.seekdive.typecheck"
    static let service=host+".credentials"
    static func requirement(_ id:String)->String { fatalError("typecheck only") }
}
SWIFT
flags=(-swift-version 5 -module-cache-path "$work/modules" -parse-as-library -typecheck)
swiftc "${flags[@]}" -D CREDENTIAL_SERVICE Sources/KeyStore.swift Sources/CredentialChannel.swift \
    CredentialService/Service.swift "$work/CredentialIdentity.swift"
swiftc "${flags[@]}" Sources/*.swift "$work/CredentialIdentity.swift"
echo "OK SeekDive app and credential service typechecked"
