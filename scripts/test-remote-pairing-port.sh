#!/bin/bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_directory="$(mktemp -d "${TMPDIR:-/tmp}/jit-pairing-port.XXXXXX")"
trap 'rm -rf "$test_directory"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "$test_directory/ModuleCache" \
  "$repo_root/Sources/RemotePairingPortResolver.swift" \
  "$repo_root/Tests/RemotePairingPortTests.swift" \
  -o "$test_directory/RemotePairingPortTests"
"$test_directory/RemotePairingPortTests"
