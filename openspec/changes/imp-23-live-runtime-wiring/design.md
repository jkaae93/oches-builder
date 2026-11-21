# Design

- **OS Process Supervision (`POSIXProcessSupervisor.swift`)**:
  - `DarwinProcessIntrospector` calls `proc_pidinfo(pid, PROC_PIDTBSDINFO, ...)` to extract `pbi_start_tvsec` and `pbi_start_tvusec`, rejecting stale PID reuse before signaling (`R7`).
  - `POSIXProcessSupervisor` launches real executables with explicit `environmentAllowlist`, bounds output streaming (default 256 KiB), masks common secret tokens (`sk-`, `Bearer `, key/token assignments) while recording redaction metadata, enforces `DispatchSourceTimer` wall-clock deadlines (`R2`), and distinguishes `.normalExitConfirmed` from `.cancelExitConfirmed` even under cancel/exit races.
  - `LiveRuntimeSessionController` persists pre-spawn intent (`Starting`), kernel-verified `Running`, streamed `runtime_events` / `event_log` rows, and terminal states via `SQLiteStore`.
- **Core RPC & Daemon (`CoreRPCDispatcher.swift`, `CoreXPCService.swift`, `OchesCoreDaemon/main.swift`)**:
  - `CoreRPCDispatcher` enforces W1 256 KiB frames, duplicate-key rejection, fail-closed `.unauthenticated` blocking outside `hello`/`bootstrap`, and `negotiateProtocol` version negotiation across analyzer, recommendation, template, export, run/cancel/observe, evaluation, and cost queries.
  - `CoreXPCListenerDelegate` sets single `setCodeSigningRequirement` peer constraints (`#available(macOS 13.0, *)`) and checks `effectiveUserIdentifier` before dispatching requests.
  - `oches-core-daemon` exposes `--self-check`, `--mode xpc`, and `--mode stdio-native-host` (using `NativeMessagingHostBridge` + `EnrolledKeyChannelAuthority` + `NoiseIKResponderHandshake`).
- **Desktop macOS RPC Bridge (`MainFlutterWindow.swift`, `macos_rpc_core_client.dart`)**:
  - `MainFlutterWindow.swift` keeps `com.oches.core/readiness` fail-closed and adds `com.oches.core/rpc` checking `OchesCoreServiceName`, `OchesCoreTeamID`, and `OchesCoreSigningIdentifier` from `Info.plist`, failing closed with `UNAVAILABLE` if missing/unsigned/timed out.
  - `MacOSRPCCoreClient` implements `OchesCoreClient` cleanly while preserving `OchesApp()` fail-closed default for widget tests.
