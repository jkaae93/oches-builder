# Proposal

Implement IMP-23 live runtime wiring for the finalized design scope:
1. Real macOS subprocess supervision (`POSIXProcessSupervisor`) with `Foundation.Process`, kernel `proc_pidinfo(PROC_PIDTBSDINFO)` process start-time tokens (`R7`), allowlisted environment isolation, stream secret redaction (`R8`), safe `SIGTERM`/`SIGINT` cancellation gated by PID+start-time verification, wall-clock timeout enforcement (`R2`), and SQLite persistence (`LiveRuntimeSessionController`).
2. Executable Swift Core daemon (`oches-core-daemon`) and authenticated XPC service (`CoreXPCService` + `CoreRPCDispatcher`) supporting `--self-check`, `--mode xpc` with mandatory Team ID & signing identifier enforcement, and `--mode stdio-native-host` Chrome Native Messaging Noise IK relay.
3. Flutter macOS Desktop XPC RPC runner bridge (`MainFlutterWindow.swift` `com.oches.core/rpc`) and `MacOSRPCCoreClient` failing closed when Core or distribution signing configuration is unavailable.
