# StikDebug integration provenance

Upstream project: <https://github.com/StikDebug/StikDebug>

Pinned commit: **`4bdfc92aa7cebd7a534f1e1ef56415f5727402de`** (3.1.13).
This is the configured `upstream/main` fetched and inspected from the user's
StikDebug repository on 2026-10-01. Remote main was reconfirmed at this commit with
`git ls-remote` on 2026-10-02. The upstream commit is dated 2026-09-28.
The full upstream GNU Affero General Public License v3.0 text is retained,
unmodified, in [LICENSE](LICENSE).

## Exact resources

These `App/ScriptResources` files are byte-identical to `StikDebug/Scripts` at the
pinned commit:

| Script | SHA-256 |
| --- | --- |
| `universal.js` | `e9828331a815c10c2077df6c66c2a974dfec235d03231aba4e50044c6015ea14` |
| `legacy.js` | `787df4678ca17fd100a1d002203bfac8771fae062175aa510da8d6af9f8167ec` |
| `Geode.js` | `6fa925200dd7916f3c670c913d409091cb687269d9efb8b18d35c2eaf73290af` |
| `maciOS.js` | `6ace44d6522eeadad3c30b189606e5a5fb803717b1a7a26ff7bc21f226b63de6` |

The app-name mapping in `App/Models/ScriptLibrary.swift` follows
`StikDebug/Support/AutoScriptAssignments.swift`. Explicit per-app assignments take
priority, followed by that mapping, then the selected default. Bundled scripts
remain read-only; custom scripts are stored separately.

## Adapted behavior

Connection diagnosis and recovery additionally follow StikDebug 3.4.0
([f83299c](https://github.com/StikDebug/StikDebug/commit/f83299ce63c6e388464dd81341b5808f29529544)
and [b4688c2](https://github.com/StikDebug/StikDebug/commit/b4688c26efeb92e63753d641e7d146b7dfb1fa65)).
The relevant upstream files are `Services/ConnectionDiagnostics.swift`,
`Services/TunnelManager.swift` and `Device/JITEnableContext.swift`. The launcher
limits Bonjour discovery to local registrations, keeps the existing VPN modes
and verifies each new protected connection independently. The scripts retain
the 3.1.13 pin above. Launcher 2.0.11 ships a separate
[idevice 0.1.69 build](../idevice/PROVENANCE.md).

Launcher 2.0.10 adapts the [StikJIT 2.0.1 DDI query fallback](https://github.com/StikDebug/StikJIT/blob/2.0.1/Sources/DDISession.swift)
and selected [StikDebug 3.4.0](https://github.com/StikDebug/StikDebug/tree/a70698fb4d720c8dfcbe98b444e28ebfb8fe2b36/StikDebug)
behavior from `Device/IdeviceFFIBridge.swift`, `Device/mountDDI.swift`,
`Device/JITEnableContext.swift`, `Services/JITExecution.swift`,
`Services/ConnectionDiagnostics.swift` and `Support/AutoScriptAssignments.swift`.
The external VPN guide links to that revision's `loopback.yaml`. Readiness
checks run on the launcher's serial worker, and the loopback test is diagnostic
only. An interrupted mount may trigger one authenticated read-only check.

Cryptex DDI mounting was already present in launcher 2.0.2. Its relevant FFI and
mounting core match the pinned StikDebug 3.1.13 implementation; 2.0.3 is not the
initial port of this functionality. The upstream
[3.1.11 release](https://github.com/StikDebug/StikDebug/releases/tag/3.1.11)
introduced cryptex mounting to address iPhone 18 Pro compatibility and documented
that on iOS 26.4 and later the mounted image persists across ordinary reboots.

The current bundled-DDI installation is launcher-specific. The asset catalog
pins `doronz88/DeveloperDiskImage` commit
`6eae353ae694bda1c421d4a3eee5459ae59c99a1` (build `27A5228h`), separate from
StikDebug's application commit. The framework ships the complete three-file
Personalized and five-file Cryptex groups in `Resources/DDI`. Local copying,
size/SHA-256 verification, a completion receipt and cache restoration replace the
earlier remote downloader. Missing or corrupt resources report an error without
a network fallback. These adaptations preserve the upstream mounting protocol
and do not forcibly unmount an already mounted system DDI. Apple's device
personalization or mounting protocol may still need network access. See
[LAUNCHER.md](../../LAUNCHER.md) for the bundled-resource contract and
physical-device verification requirements. Existing upstream license notices
remain unmodified.

The application catalog, entitlement interpretation, app launch, process control,
device metadata, provisioning-profile operations, and location-service calls
follow the relevant operations in `StikDebug/Device/IdeviceFFIBridge.swift` and
`StikDebug/Device/JITEnableContext.swift`. They are adapted into
`Sources/DeviceTools.swift`, `Sources/DeviceMetadata.swift`, and framework API
models with scoped FFI ownership, checked results, and input validation. The
application UI shows only targets whose device-reported entitlements contain
`get-task-allow`, excluding the launcher itself. Its lazy icon loading calls
SpringBoard services, with bounded thumbnails/cache and a fallback for an
unavailable icon.

`Sources/DebugHeartbeatSession.swift` follows StikDebug's debugger heartbeat
behavior. It owns its own tunnel/handles and uses a worker thread; cancellation
requests do not free a handle while that thread may still be using it.

The new SwiftUI application uses four tabs—Applications, Setup, Tools, and
Settings—to bring those services together with the existing StikJIT framework,
on-device pairing, and the embedded VPN. It is not the upstream StikDebug app
rebranded without changes, nor a claim of complete upstream UI/API compatibility.

## Pairing-guide reference

The guide takes design cues from the user's local **`codex/pikmin-helper`** branch,
particularly its current `Views/OnDevicePairingView.swift`,
`Core/PairingGuidePolicy.swift`, and preflight/DDI presentation. That working tree
contained uncommitted changes and was inspected without modifying or merging it.
The reference is the local working tree, not a claim that all guide changes belong
to a published upstream commit.

The integration preserves the requested seven-step order, the **StikDebug** host
name, a prominent real PIN, and actionable connection preparation. It retains
its own cancellable pairing session, atomic protected record storage, bounded
background lifetime, and notification cleanup. The app cannot observe or mark
manual Settings actions complete. The Pikmin branch's HealthKit, walking/step
writing, VIP/subscription, and proxy workflows are not included.

## Local connection checks

Earlier launcher versions referenced the local `codex/pikmin-helper`
signed-license implementation. That commercial authorization flow was removed in
2.0.8, including its UDID reads, website requests, signature checks and offline
access cache. It is no longer part of this integration.

The launcher retains `StikJIT.checkDeviceConnection`, which checks the selected
endpoint and performs a paired device-service handshake. Since 2.0.9 each
protected tunnel compares the connected device's lockdown UDID locally with
the signed offline credential. The identifier is never sent to a website.
Connection generation and cancellation checks protect queued device operations.
Setup requires pairing, Developer Mode, Wi-Fi and a working local tunnel. JIT
preparation also uses the bundled developer image when a mounted DDI is needed.
These technical checks grant no commercial license and send no registration
request. See [LAUNCHER.md](../../LAUNCHER.md) for current setup and distribution
requirements.

## Compatibility boundaries

- Real installed-app icons require a connected, prepared device; unavailable
  icons use a fallback. The launcher retains its bundled application icon.
- The Applications tab only exposes debuggable targets. Target-app protocol
  compatibility still depends on the OS, hardware, and selected script.
- The script host supplies `get_pid`, `send_command`, `prepare_memory_region`,
  `log`, and device-capability-backed `hasTXM`. `resume_app()` and
  `take_screenshot()` explicitly report unsupported operations. Custom scripts
  cannot assume the full upstream scripting host is present.
- Script success requires acknowledged attachment, nonempty memory preparation,
  and explicit detachment. A no-op JavaScript return is not JIT success.
- Device syslog stopping remains cooperative because the bundled FFI has no
  interrupt for a pending log read. The app waits for that read to return before
  releasing handles or starting a replacement stream.
- Shortcuts and the `jitlauncher`/`stikpair` URL schemes require in-app confirmation,
  prior preparation, and a working paired-device connection. Arbitrary external
  scripts and upstream `stikdebug://` compatibility are not provided.
- This build needs signing with the app/extension VPN entitlements and physical
  device acceptance. Neither an unsigned archive nor a simulator preview verifies
  a real pairing, VPN, or target JIT session.

## Other integrated components and attribution

The application's Bundle ID remains **`com.stik.StikPair`**, with the
**`com.stik.StikPair.TunnelProv`** extension. Its display name remains JIT启动器 /
JIT啟動器. These integration identifiers do not imply official upstream branding.

The StikJIT starting point is `32287268fa5824f9edce4cb359f5833ce0cf7b00`.
LocalDevVPN is pinned separately at
`af3fd697803ada4ac2b8d518358f5ab0a534844c`; its provenance and retained licenses are
in `ThirdParty/LocalDevVPN`. Those components are not sourced from StikDebug.

The combined launcher application and StikDebug-derived additions are distributed
under AGPL-3.0. Pre-existing StikJIT files retain their MPL-2.0 notices, and
LocalDevVPN retains its included license notices. Preserve these source and
license files when distributing this integrated version. The app's About screen
credits the upstream projects and includes their retained license texts.
