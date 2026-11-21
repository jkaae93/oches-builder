import Foundation
import XCTest
@testable import OchesCore

final class POSIXProcessSupervisorTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try makeTempDirectory("posix-proc-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makePreparedController(attemptID: String, wsID: String = "ws-proc") throws -> (
        controller: LiveRuntimeSessionController,
        enforcer: AuthorizationEnforcer,
        snapshot: CapabilitySnapshot,
        scope: CapabilityScope
    ) {
        let dbPath = tempDir.appendingPathComponent("runtime.sqlite").path
        let store = try SQLiteStore(path: dbPath, workspaceID: wsID, initialStoreGeneration: "gen-1")
        let enforcer = try AuthorizationEnforcer(store: store)
        let gate = try RuntimePrepareAndStartGate(store: store)
        let controller = LiveRuntimeSessionController(store: store, gate: gate)

        let scope = CapabilityScope(
            installationID: "inst-local",
            executableIdentity: "/bin/echo",
            cliVersion: "1.0.0",
            adapterVersion: "0.1.0",
            osVersionArch: "macOS-26.4-arm64",
            accountRef: "local-acct",
            accountType: .apiKey,
            workspaceID: wsID,
            workspaceLocationAuthority: "local",
            workspaceTrust: true,
            clientID: "desktop-1",
            clientKind: "desktop",
            negotiatedProtocolMajorMinor: "1.0",
            policyVersion: 1
        )
        let entries = CapabilityID.allCases.map {
            CapabilityEntry(capabilityID: $0, status: .supported, basis: .verifiedInOches, evidenceRef: "posix-test", observedAt: 1000)
        }
        let snapshot = CapabilitySnapshot(snapshotID: "snap-1", scope: scope, entries: entries, observedAt: 1000)
        let rev = RevisionRef(objectID: "task-1", storeGeneration: "gen-1", revision: "1")

        _ = try controller.prepare(PrepareAttemptInput(
            attemptID: attemptID,
            workspaceID: wsID,
            runID: "run-1",
            taskID: "task-1",
            taskRevision: rev,
            instanceRevision: rev,
            installationID: "inst-local",
            accountRef: "local-acct",
            bindingDigest: "bind-1",
            executionRequestDigest: "exec-1",
            callerScopes: [.runRequest],
            snapshot: snapshot,
            requestedScope: scope
        ))

        try enforcer.recordApproval(ApprovalRecord(
            approvalID: "app-exec-\(attemptID)",
            kind: .execution,
            subjectClientID: "desktop-1",
            decidedByActorID: "user-1",
            workspaceID: wsID,
            normalizedTarget: tempDir.path,
            allowedScopes: [.runRequest],
            binding: ApprovalBinding(
                runID: "run-1",
                taskRevision: rev,
                preparedAttemptID: attemptID,
                instanceRevision: rev,
                bindingDigest: "bind-1",
                capabilitySnapshotID: "snap-1",
                executionRequestDigest: "exec-1"
            ),
            policyVersion: 1,
            issuedAt: 900,
            expiresAt: 5000,
            status: .approved
        ), decidedByTrustedUI: true)

        return (controller, enforcer, snapshot, scope)
    }

    func testRealEchoLaunchKernelStartTokenAllowlistEnvAndSecretRedaction() throws {
        let setup = try makePreparedController(attemptID: "att-echo")
        let plan = ProviderInvocationPlan(
            providerName: "local-test",
            executablePath: "/bin/sh",
            arguments: [
                "-c",
                "echo \"hello sk-secretToken987654321 and Bearer my_secret_token_xyz\"; env",
            ],
            workingDirectory: tempDir.path,
            environmentAllowlist: ["OCHES_ALLOWED_VAR": "only-this", "PATH": "/usr/bin:/bin"],
            wallClockLimitSeconds: 10,
            budgetEnforcedByProvider: false,
            redactionIncompleteNotice: "pattern masking only"
        )

        let started = try setup.controller.start(
            StartAttemptInput(
                attemptID: "att-echo",
                requestID: "req-echo",
                actorID: "user-1",
                clientID: "desktop-1",
                executionApprovalID: "app-exec-att-echo",
                snapshot: setup.snapshot,
                requestedScope: setup.scope,
                nowEpochSeconds: 1000
            ),
            plan: plan
        )
        XCTAssertNotNil(started.pid)
        XCTAssertTrue(started.processStartToken?.hasPrefix("darwin-\(started.pid ?? 0)-") == true)

        let exitEvent = setup.controller.supervisor.waitForExit(attemptID: "att-echo", timeoutSeconds: 5.0)
        XCTAssertEqual(exitEvent, .normalExitConfirmed)

        // Wait briefly for terminationHandler's SQLite update commit
        let deadline = Date().addingTimeInterval(2.0)
        var page = try setup.controller.observe(attemptID: "att-echo")
        while page.attempt.state != .succeeded && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            page = try setup.controller.observe(attemptID: "att-echo")
        }
        XCTAssertEqual(page.attempt.state, .succeeded)

        let joinedPayloads = page.events.map(\.payloadJSON).joined(separator: "\n")
        XCTAssertTrue(joinedPayloads.contains("OCHES_ALLOWED_VAR=only-this"))
        XCTAssertTrue(joinedPayloads.contains("[REDACTED_SECRET]"))
        XCTAssertFalse(joinedPayloads.contains("sk-secretToken987654321"))
        XCTAssertFalse(joinedPayloads.contains("my_secret_token_xyz"))
    }

    func testRealSleepCancellationWithPIDReuseGuardAndWallClockTimeout() throws {
        // 1. Real SIGTERM cancellation + PID reuse guard
        let setup1 = try makePreparedController(attemptID: "att-cancel")
        let sleepPlan = ProviderInvocationPlan(
            providerName: "local-test",
            executablePath: "/bin/sleep",
            arguments: ["15"],
            workingDirectory: tempDir.path,
            environmentAllowlist: [:],
            wallClockLimitSeconds: 30,
            budgetEnforcedByProvider: false,
            redactionIncompleteNotice: "pattern masking only"
        )
        let started1 = try setup1.controller.start(
            StartAttemptInput(
                attemptID: "att-cancel",
                requestID: "req-cancel",
                actorID: "user-1",
                clientID: "desktop-1",
                executionApprovalID: "app-exec-att-cancel",
                snapshot: setup1.snapshot,
                requestedScope: setup1.scope,
                nowEpochSeconds: 1000
            ),
            plan: sleepPlan
        )
        let realPID = try XCTUnwrap(started1.pid)
        let realToken = try XCTUnwrap(started1.processStartToken)

        // Mismatched start token must NEVER signal or kill the real process
        XCTAssertFalse(setup1.controller.supervisor.requestCancel(
            attemptID: "att-cancel",
            expected: ProcessIdentity(pid: realPID, processStartToken: "darwin-\(realPID)-0.0", attemptID: "att-cancel")
        ))
        XCTAssertTrue(DarwinProcessIntrospector.isSameLiveProcess(
            ProcessIdentity(pid: realPID, processStartToken: realToken, attemptID: "att-cancel")
        ))

        // Valid cancel transitions state -> CancelRequested -> SIGTERM -> Cancelled
        let afterReq = try setup1.controller.requestCancel(attemptID: "att-cancel", signal: SIGTERM, nowEpochSeconds: 1001)
        XCTAssertEqual(afterReq.state, .cancelRequested)
        let exit1 = setup1.controller.supervisor.waitForExit(attemptID: "att-cancel", timeoutSeconds: 5.0)
        XCTAssertEqual(exit1, .cancelExitConfirmed)

        // 2. Wall-clock timeout enforces R2 interruption
        let setup2 = try makePreparedController(attemptID: "att-timeout", wsID: "ws-proc")
        let timeoutPlan = ProviderInvocationPlan(
            providerName: "local-test",
            executablePath: "/bin/sleep",
            arguments: ["15"],
            workingDirectory: tempDir.path,
            environmentAllowlist: [:],
            wallClockLimitSeconds: 1,
            budgetEnforcedByProvider: false,
            redactionIncompleteNotice: "pattern masking only"
        )
        _ = try setup2.controller.start(
            StartAttemptInput(
                attemptID: "att-timeout",
                requestID: "req-timeout",
                actorID: "user-1",
                clientID: "desktop-1",
                executionApprovalID: "app-exec-att-timeout",
                snapshot: setup2.snapshot,
                requestedScope: setup2.scope,
                nowEpochSeconds: 1000
            ),
            plan: timeoutPlan
        )
        let exit2 = setup2.controller.supervisor.waitForExit(attemptID: "att-timeout", timeoutSeconds: 5.0)
        XCTAssertEqual(exit2, .interruptionConfirmed)
    }
}
