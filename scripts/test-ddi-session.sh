#!/bin/bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_directory="$(mktemp -d "${TMPDIR:-/tmp}/jit-ddi-session.XXXXXX")"
trap 'rm -rf "$test_directory"' EXIT
xcrun clang -I "$repo_root/idevice" -include stdio.h -c "$repo_root/Tests/DDISessionStub.c" -o "$test_directory/transport.o"
xcrun swiftc -parse-as-library -enable-library-evolution -O -module-cache-path "$test_directory/ModuleCache" \
  -I "$repo_root/idevice" \
  "$repo_root/Sources/StikJITError.swift" \
  "$repo_root/Sources/ConnectionRecovery.swift" \
  "$repo_root/Sources/IdeviceFFI.swift" \
  "$repo_root/Sources/DDISession.swift" \
  "$repo_root/Tests/DDISessionTests.swift" \
  "$test_directory/transport.o" -o "$test_directory/DDISessionTests"
"$test_directory/DDISessionTests"
