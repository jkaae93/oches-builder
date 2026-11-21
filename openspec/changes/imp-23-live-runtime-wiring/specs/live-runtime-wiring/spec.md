# Live Runtime Wiring, Daemon, and macOS XPC RPC

## ADDED Requirements

### Requirement: Real macOS subprocess supervision with kernel start-time tokens and secret redaction
The runtime supervisor SHALL execute processes via `Foundation.Process` with an explicit `environmentAllowlist`, record kernel `proc_pidinfo(PROC_PIDTBSDINFO)` start-time tokens (`R7`), verify PID+token equality before sending `SIGTERM`/`SIGINT` (`R6`/`R7`), enforce wall-clock deadlines (`R2`), mask secret patterns in normalized logs (`R8`), and persist attempt/event state in SQLite without falsely reporting `.cancelled` on normal concurrent exit.

#### Scenario: Real subprocess launch, allowlisted env, secret masking, timeout, and PID reuse guard
- **WHEN** a real subprocess runs cleanly, prints a secret token, hits a wall-clock timeout, is canceled with `SIGTERM`, or is checked with a mismatched `processStartToken`
- **THEN** only allowlisted env vars are exposed, secret substrings are redacted in normalized events, timeouts report `.interruptionConfirmed`, matching cancel kills cleanly, and stale tokens never signal another process

### Requirement: Authenticated Core RPC, XPC listener, executable daemon, and Desktop XPC wiring
The `oches-core-daemon` executable SHALL fail closed on missing signing/origin configuration, enforce authenticated peer identity and W8 protocol negotiation in `CoreRPCDispatcher`, serve XPC (`--mode xpc`) and Chrome Native Messaging stdio (`--mode stdio-native-host`), and connect to Flutter macOS Desktop via `com.oches.core/rpc` (`MacOSRPCCoreClient`) while keeping unsigned readiness fail-closed.

#### Scenario: Unauthenticated RPC rejection, daemon self-check/stdio-native-host, and Desktop fail-closed XPC
- **WHEN** an unauthenticated caller sends privileged RPC commands, `oches-core-daemon --self-check` or `--mode stdio-native-host` is invoked, or Flutter Desktop runs without valid macOS XPC signing configuration
- **THEN** unauthenticated RPC returns `AUTH_FAILED`, daemon modes operate per manifest/origin gates, and Desktop fails closed with `UNAVAILABLE`
