# IMP-23 Live Runtime Wiring, Core Daemon & macOS XPC RPC Evidence

- **OpenSpec**: [proposal.md](../openspec/changes/imp-23-live-runtime-wiring/proposal.md) · [design.md](../openspec/changes/imp-23-live-runtime-wiring/design.md) · [spec.md](../openspec/changes/imp-23-live-runtime-wiring/specs/live-runtime-wiring/spec.md)
- **Implementation**:
  - OS Process Supervisor & SQLite Runtime Bridge: [POSIXProcessSupervisor.swift](../core/Sources/OchesCore/POSIXProcessSupervisor.swift), [RuntimePrepareAndStartGate.swift](../core/Sources/OchesCore/RuntimePrepareAndStartGate.swift)
  - Authenticated Core RPC & XPC Listener/Client: [CoreRPCDispatcher.swift](../core/Sources/OchesCore/CoreRPCDispatcher.swift), [CoreXPCService.swift](../core/Sources/OchesCore/CoreXPCService.swift)
  - Executable Core Daemon (`oches-core-daemon`): [main.swift](../core/Sources/OchesCoreDaemon/main.swift), [Package.swift](../core/Package.swift)
  - Flutter Desktop macOS Runner & Client: [MainFlutterWindow.swift](../apps/desktop/macos/Runner/MainFlutterWindow.swift), [macos_rpc_core_client.dart](../apps/desktop/lib/core/macos_rpc_core_client.dart), [main.dart](../apps/desktop/lib/main.dart)
- **Verification**:
  - `openspec validate imp-23-live-runtime-wiring --strict` -> PASS
  - `swift build --package-path core` + `core/.build/debug/oches-core-daemon --self-check` -> PASS (`"ok": true`, `"modes": ["xpc", "stdio-native-host", "self-check"]`)
  - `swift test --package-path core` -> **182/182 PASS** (including `POSIXProcessSupervisorTests` 2/2 and `CoreRPCAndDaemonTests` 3/3 using real `/bin/sh` & `/bin/sleep` processes, Darwin `proc_pidinfo(PROC_PIDTBSDINFO)` kernel start-time tokens, allowlisted environment isolation, `SIGTERM` & timeout cancellation, secret redaction, and real `oches-core-daemon` `--self-check` + `--mode stdio-native-host` framing)
  - `apps/desktop`: `dart format` (0 changed), `flutter analyze`, `flutter test`, and `flutter build macos --debug` executed cleanly
- **Remaining Intentional Product / Design Decisions (`NOT RUN` / Pending Design Decision)**:
  - Live external Provider CLI execution (`claude` / `codex` billable runs): **NOT RUN**
  - Apple Developer ID distribution signing + hardened runtime + Apple notarization for signed live XPC between Desktop and Core daemon: **NOT RUN** (`Info.plist` `OchesCoreServiceName` / `OchesCoreTeamID` / `OchesCoreSigningIdentifier` intentionally left unconfigured so local unsigned builds fail closed cleanly)
  - VS Code Extension <-> Core local IPC transport choice (`stdio` helper vs local socket revision), launchd `SMAppService` vs app-embedded `.xpc` bundle layout, and macOS Independent Observer daemon implementation remain separate architectural decisions before full end-to-end distribution.
