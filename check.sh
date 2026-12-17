#!/bin/bash
# Type checks and in-memory tests. No credentials, app launch or network calls.
set -euo pipefail
cd "$(dirname "$0")"
for script in check.sh build.sh release-path.sh CredentialService/build.sh; do /bin/bash -n "$script"; done
plutil -lint Info.plist CredentialService/Info.plist
work="$(mktemp -d "$PWD/.check.XXXXXX")"
cleanup() {
    if [[ "$work" == "$PWD"/.check.?????? ]]; then
        /bin/rm -rf -- "$work"
    fi
}
trap cleanup EXIT
# The release build generates its own identity from the signing certificate.
# Only the offline wheel fixture and the type checks use this stub.
cat > "$work/CredentialIdentity.swift" <<'SWIFT'
enum CredentialIdentity {
    static let host="org.seekdive.typecheck"
    static let service=host+".credentials"
    static func requirement(_ id:String)->String { fatalError("typecheck only") }
}
SWIFT
flags=(-swift-version 5 -module-cache-path "$work/modules" -parse-as-library)
swiftc "${flags[@]}" -typecheck -D CREDENTIAL_SERVICE Sources/KeyStore.swift Sources/CredentialChannel.swift \
    CredentialService/Service.swift "$work/CredentialIdentity.swift"
swiftc "${flags[@]}" -typecheck Sources/*.swift "$work/CredentialIdentity.swift"
echo "OK SeekDive app and credential service typechecked"

swiftc "${flags[@]}" Sources/Core.swift Tests/ModelPrivacyTest.swift -o "$work/privacy"
"$work/privacy"

swiftc "${flags[@]}" Sources/{Core,Voice,ContinuousVoice,Takeover,BookmarkStore,AgentProtocol,AssistantAgent,TaskMemory}.swift \
    Tests/OfflineChecks.swift -o "$work/offline-checks"
"$work/offline-checks"

swiftc "${flags[@]}" Sources/{Core,Takeover,Screen,WindowFeed,ClickExecutor,MacControls}.swift \
    "$work/CredentialIdentity.swift" Tests/WheelEventTest.swift -o "$work/wheel-checks"
"$work/wheel-checks"

swiftc "${flags[@]}" Sources/{Core,LongTermMemory}.swift Tests/LongTermMemoryTest.swift -o "$work/preferences"
"$work/preferences"

swiftc "${flags[@]}" Sources/{Core,Takeover,BookmarkStore,AgentProtocol,AssistantAgent,TaskMemory}.swift \
    Tests/TaskMemoryTest.swift -o "$work/task-memory"
"$work/task-memory"
