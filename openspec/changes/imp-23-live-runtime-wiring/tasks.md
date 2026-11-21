# Tasks

- [x] Create `openspec/changes/imp-23-live-runtime-wiring/` proposal, design, tasks, and spec delta.
- [x] Implement `POSIXProcessSupervisor.swift` and `LiveRuntimeSessionController`.
- [x] Implement `CoreRPCDispatcher.swift`, `CoreXPCService.swift`, and executable `OchesCoreDaemon/main.swift` (`Package.swift`).
- [x] Wire Flutter macOS Runner (`MainFlutterWindow.swift` `com.oches.core/rpc`) and `MacOSRPCCoreClient` (`main.dart` + `macos_rpc_core_client.dart`).
- [x] Add `POSIXProcessSupervisorTests.swift`, `CoreRPCAndDaemonTests.swift`, and `macos_rpc_core_client_test.dart`, run all build/test suites including `flutter build macos --debug`, and write `docs/imp-23-live-runtime-evidence.md`.
