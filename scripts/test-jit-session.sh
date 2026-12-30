#!/bin/bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_directory="$(mktemp -d "${TMPDIR:-/tmp}/jit-session-tests.XXXXXX")"
trap 'rm -rf "$test_directory"' EXIT
xcrun clang -I "$repo_root/idevice" -c "$repo_root/Tests/JITSessionStub.c" -o "$test_directory/transport.o"
xcrun swiftc -parse-as-library -enable-library-evolution -module-cache-path "$test_directory/ModuleCache" -I "$repo_root/idevice" \
  "$repo_root/Sources/StikJITError.swift" \
  "$repo_root/Sources/IdeviceFFI.swift" \
  "$repo_root/Sources/DebugAttachResponse.swift" \
  "$repo_root/Sources/JITExecutionMode.swift" \
  "$repo_root/Sources/JITSession.swift" \
  "$repo_root/Tests/JITSessionTests.swift" \
  "$test_directory/transport.o" -o "$test_directory/JITSessionTests"
"$test_directory/JITSessionTests"
