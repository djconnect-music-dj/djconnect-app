#!/bin/bash
set -euo pipefail
here=$(cd -- "$(dirname -- "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
common=("$here/../../../Sources/DJConnectCore/DJConnectMacCanaryWire.swift"
        "$here/MacRuntimeWitness.swift" "$here/MacPreReadyXPC.swift" "$here/MacCanaryBroker.swift" "$here/MacCanaryProtectedSender.swift" "$here/MacCanaryProtectedPhases.swift")
swiftc -typecheck -swift-version 6 "${common[@]}"
swiftc -swift-version 6 -D OFFLINE_MAC_RUNTIME_WITNESS_FIXTURE "${common[@]}" \
  "$here/TestMacRuntimeWitness.swift" "$here/TestMacPreReadyXPC.swift" "$here/TestMacCanaryBroker.swift" "$here/TestMacCanaryPhases.swift" -o "$scratch/test"
"$scratch/test"
