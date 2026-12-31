# idevice in JIT Launcher 2.0.11 (22)

The arm64 iOS library is built from [jkcoxson/idevice v0.1.69](https://github.com/jkcoxson/idevice/tree/a4a31b1f1e0406dd2c8f4236fb797a35cc434bd3)
with the original Cargo.lock, including jktcp 0.1.8 and plist_ffi 0.1.6.
The upstream [license](LICENSE) is included. The Swift module remains
`idevice` and the application still links a static archive into StikJIT.

The only Rust source changes are in
[the diagnostic patch](../../scripts/idevice-0.1.69-stages.patch).
The original C entry point keeps its ABI. The added
`tunnel_create_rppairing_with_stages` accepts an optional synchronous callback
and borrowed context. It reports fixed labels before each operation and
retains neither argument. Native error codes and retry decisions remain with
their existing owners. The callback must return promptly without re-entering
the Rust runtime. Never forward pairing data or native trace dumps to it.

## Rebuilding the device library

Run from the launcher repository root with Xcode 26.6, Rust 1.101.0, the
`aarch64-apple-ios` target and CMake. The application itself still targets
iOS 17.4. Use a fresh checkout for the native build.

```sh
set -eu
root="$PWD"
work="$(mktemp -d)"
git clone --depth 1 --branch v0.1.69 https://github.com/jkcoxson/idevice.git "$work/idevice"
cd "$work/idevice"
test "$(git rev-parse HEAD)" = a4a31b1f1e0406dd2c8f4236fb797a35cc434bd3
git apply "$root/scripts/idevice-0.1.69-stages.patch"
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
export CARGO_TARGET_DIR="$work/target"
cd ffi
export BINDGEN_EXTRA_CLANG_ARGS="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path)"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CARGO_PROFILE_RELEASE_LTO=off
export CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS="-Cembed-bitcode=no --remap-path-prefix=$(cd .. && pwd -P)=/source/idevice --remap-path-prefix=$CARGO_HOME=/cargo --remap-path-prefix=$CARGO_TARGET_DIR=/build"
cargo build --locked --release --target aarch64-apple-ios --features obfuscate
lib="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libidevice_ffi.a"
sed 's/[[:blank:]]*$//' idevice.h > "$work/idevice.h"
xcrun lipo -info "$lib"
xcrun nm --no-llvm-bc -gjU "$lib" | grep '^_tunnel_create_rppairing_with_stages$'
shasum -a 256 "$lib" "$work/idevice.h"
```

Use the generated header and archive together. Only trailing whitespace is
removed from the header. The iOS feature set follows upstream's `apple-build`.
Disabling Cargo LTO and embedded bitcode in the project crates avoids passing
Rust LLVM 23 intermediate code to older Apple tools. Inspect native symbols
with `--no-llvm-bc` because the prebuilt Rust standard library can still
include its own bitcode. The shipped binary is an iOS arm64 Mach-O.

| Input or output | SHA-256 for this build |
| --- | --- |
| Cargo.lock | `427e2fa99d488e14a8fb87c13e3a250c9550902c3574a416a29879e966466a66` |
| Diagnostic patch | `9deb31584b45ac0c88a3f7aceaed52c8b8fb98d99f76506500fafe723b89de42` |
| idevice.h | `c5feec779859c8f74e3c7ce85332dfe174688a0dc9debbca49e88c8bab91d2f0` |
| libidevice_ffi.a | `540541972532f6f951bed2d08c0a3911c58c36f6a58078ff8a7de14b8bd60016` |

## Native loopback check on Apple silicon

From the same patched `ffi` directory, build a separate macOS test library.
Keep the device archive and header above for the iOS package.

```sh
export BINDGEN_EXTRA_CLANG_ARGS="--sysroot=$(xcrun --sdk macosx --show-sdk-path)"
CARGO_PROFILE_DEV_DEBUG=0 cargo build --locked --target aarch64-apple-darwin --features obfuscate
host="$CARGO_TARGET_DIR/aarch64-apple-darwin/debug"
xcrun clang -Wall -Wextra -Werror -I. "$root/Tests/IdeviceStageSmoke.c" \
  -L"$host" -lidevice_ffi -Wl,-rpath,"$host" -o "$work/smoke"
"$work/smoke"
```

The test checks a refused TCP connection and a reset during the pairing
exchange on 127.0.0.1. It uses a transient record in memory. Run
`scripts/test-device-binding.sh` for injected failures at all eight stages,
retry timing and binding checks. Real VPN routing, DDI mounting and JIT
attachment still require testing on a signed physical device.
