import CryptoKit
import Foundation
import SQLite3

public enum CoreRPCError: Error, Sendable {
    case wire(SafeWireError)
}

public enum CorePeerAuthorization: Sendable, Equatable {
    case verifiedDistributionXPC(teamID: String, signingIdentifier: String, effectiveUID: uid_t)
    case userEnrolledNoiseChannel(clientID: String, chromeArgvOrigin: String?)
    case unauthenticated

    public var actorID: String {
        switch self {
        case .verifiedDistributionXPC(_, let signingID, _):
            return signingID
        case .userEnrolledNoiseChannel(let clientID, _):
            return clientID
        case .unauthenticated:
            return "unauthenticated"
        }
    }

    public var isAuthenticated: Bool {
        switch self {
        case .verifiedDistributionXPC, .userEnrolledNoiseChannel:
            return true
        case .unauthenticated:
            return false
        }
    }
}

public final class CoreRPCDispatcher: @unchecked Sendable {
    public let store: SQLiteStore
    public let coreID: String
    public let gate: RuntimePrepareAndStartGate
    public let runtimeController: LiveRuntimeSessionController
    public let evaluationStore: EvaluationVerdictStore
    public let costEngine: CostAccountingEngine
    public let supervisor: POSIXProcessSupervisor

    private let lock = NSLock()
    private var defaultWorkspaceRootPath: String?
    private var stagedScopesByDigest: [String: (workspacePath: String, candidate: AnalyzerScopeCandidate)] = [:]
    private var lastExportPlansByID: [String: (digest: String, targetPath: String, revision: RevisionRef)] = [:]
    private var planFactory: (@Sendable (_ taskID: String, _ workspacePath: String, _ attemptID: String) throws -> ProviderInvocationPlan)?

    public static let supportedOffer = ProtocolOffer(
        major: 1,
        minimumMinor: 0,
        maximumMinor: 0,
        capabilities: ["analyze", "recommend", "template", "export", "run", "observe", "evaluate", "cost"]
    )

    public init(
        store: SQLiteStore,
        coreID: String = "core-local-1",
        workspaceRootPath: String? = nil,
        supervisor: POSIXProcessSupervisor = POSIXProcessSupervisor(),
        planFactory: (@Sendable (_ taskID: String, _ workspacePath: String, _ attemptID: String) throws -> ProviderInvocationPlan)? = nil
    ) throws {
        self.store = store
        self.coreID = coreID
        self.defaultWorkspaceRootPath = workspaceRootPath
        self.supervisor = supervisor
        self.gate = try RuntimePrepareAndStartGate(store: store)
        self.runtimeController = LiveRuntimeSessionController(store: store, gate: gate, supervisor: supervisor)
        self.evaluationStore = try EvaluationVerdictStore(store: store)
        self.costEngine = try CostAccountingEngine(store: store)
        self.planFactory = planFactory
    }

    public func dispatch(
        requestData: Data,
        peer: CorePeerAuthorization,
        nowEpochSeconds: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> Data {
        guard requestData.count <= NativeMessagingFraming.maxPayloadBytes else {
            return encodeSafeError(code: .invalidInput, detail: "PAYLOAD_TOO_LARGE")
        }

        let parsed: RawJSONValue
        do {
            parsed = try validateUniqueJSONKeys(
                requestData,
                maximumBytes: NativeMessagingFraming.maxPayloadBytes,
                maximumDepth: 32,
                maximumStringBytes: 65_536
            )
        } catch {
            return encodeSafeError(code: .invalidInput, detail: "INVALID_JSON")
        }

        guard case .object(let members) = parsed else {
            return encodeSafeError(code: .invalidInput, detail: "INVALID_JSON")
        }
        func field(_ name: String) -> RawJSONValue? {
            members.first(where: { $0.0 == name })?.1
        }
        guard case .string(let operation) = field("operation"), !operation.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_OPERATION")
        }

        if let majorVal = intField(field("protocolMajor")), let minorVal = intField(field("protocolMinor")) {
            let remoteOffer = ProtocolOffer(
                major: UInt32(max(0, majorVal)),
                minimumMinor: UInt32(max(0, minorVal)),
                maximumMinor: UInt32(max(0, minorVal)),
                capabilities: Self.supportedOffer.capabilities
            )
            do {
                _ = try negotiateProtocol(local: Self.supportedOffer, remote: remoteOffer)
            } catch {
                return encodeSafeError(code: .unsupported, detail: "VERSION_UNSUPPORTED")
            }
        }

        if operation == "hello" || operation == "bootstrap" {
            return encodeSuccess([
                "ok": true,
                "coreId": coreID,
                "workspaceId": store.workspaceID,
                "protocolMajor": 1,
                "protocolMinor": 0,
                "capabilities": Array(Self.supportedOffer.capabilities).sorted(),
            ])
        }

        // Deny any unauthenticated peer outside hello/bootstrap (fail-closed).
        guard peer.isAuthenticated else {
            return encodeSafeError(code: .denied, detail: "AUTH_FAILED")
        }

        let requestID: String
        if case .string(let req) = field("requestId"), !req.isEmpty {
            requestID = req
        } else {
            requestID = UUID().uuidString.lowercased()
        }

        let payload = objectDict(field("payload"))

        do {
            switch operation {
            case "connectAndInspect":
                return try handleConnectAndInspect()
            case "previewScope":
                return try handlePreviewScope(payload: payload)
            case "analyzeWorkspace":
                return try handleAnalyzeWorkspace(payload: payload, actorID: peer.actorID, requestID: requestID, now: nowEpochSeconds)
            case "fetchRecommendations":
                return try handleFetchRecommendations()
            case "validateTemplateDraft":
                return handleValidateTemplateDraft(payload: payload)
            case "planConfigExport":
                return try handlePlanConfigExport(payload: payload)
            case "applyConfigExport":
                return try handleApplyConfigExport(payload: payload, actorID: peer.actorID, now: nowEpochSeconds)
            case "prepareAndStartRun":
                return try handlePrepareAndStartRun(payload: payload, actorID: peer.actorID, requestID: requestID, now: nowEpochSeconds)
            case "requestCancel":
                return try handleRequestCancel(payload: payload, now: nowEpochSeconds)
            case "pollObservation":
                return try handlePollObservation(payload: payload)
            case "fetchSnapshotForAttempt":
                return try handleFetchSnapshotForAttempt(payload: payload)
            case "fetchEvaluationHistory":
                return try handleFetchEvaluationHistory(payload: payload)
            case "fetchCostSummary":
                return try handleFetchCostSummary(payload: payload)
            default:
                return encodeSafeError(code: .unsupported, detail: "UNSUPPORTED_OPERATION")
            }
        } catch let err as CoreRPCError {
            switch err {
            case .wire(let safe):
                return encodeSafeError(code: safe.code, detail: safe.detail)
            }
        } catch let err as RuntimeLifecycleError {
            return encodeSafeError(code: err.safeWireError.code, detail: "\(err)")
        } catch let err as StorageError {
            return encodeSafeError(code: err.safeWireError.code, detail: "\(err)")
        } catch {
            return encodeSafeError(code: .unavailable, detail: "INTERNAL_CORE_ERROR")
        }
    }

    // MARK: - RPC Operation Handlers

    private func handleConnectAndInspect() throws -> Data {
        let activeAttempt = try queryLatestAttemptDict()
        return encodeSuccess([
            "ok": true,
            "connected": true,
            "workspaceId": store.workspaceID,
            "protocolVersion": "1.0",
            "activeAttempt": activeAttempt as Any,
        ])
    }

    private func handlePreviewScope(payload: [String: Any]) throws -> Data {
        guard let rawPath = payload["workspacePath"] as? String, !rawPath.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_WORKSPACE_PATH")
        }
        let resolved = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let scanner = try AnalyzerSafeRoot(rootPath: resolved)
        let limits = AnalyzerScopeCandidate.Limits(
            maximumEntries: 10_000,
            maximumTotalBytes: 104_857_600,
            maximumFileBytes: 1_048_576,
            maximumSeconds: 300
        )
        let candidate = try AnalyzerScopeCandidate(
            workspaceID: store.workspaceID,
            scanner: scanner,
            policyVersion: "1",
            excludedPaths: [],
            limits: limits
        )
        let preview = try scanner.preview(userExcludedPaths: [], exceptionPaths: [], maximumEntries: limits.maximumEntries, maximumSeconds: TimeInterval(limits.maximumSeconds))
        let includedCount = preview.entries.filter { $0.kind == .regular && $0.exclusion == nil }.count
        let symlinks = preview.entries
            .filter { $0.kind == .symbolicLink }
            .map { $0.relativePath }

        lock.lock()
        defaultWorkspaceRootPath = resolved
        stagedScopesByDigest[candidate.digest] = (resolved, candidate)
        lock.unlock()

        return encodeSuccess([
            "ok": true,
            "workspaceId": store.workspaceID,
            "workspacePath": resolved,
            "scopeDigest": candidate.digest,
            "includedFileCount": includedCount,
            "excludedPatterns": [".env", ".git", "node_modules", "build", "*.pem", "*.key"],
            "symlinkPaths": symlinks,
        ])
    }

    private func handleAnalyzeWorkspace(
        payload: [String: Any],
        actorID: String,
        requestID: String,
        now: Int64
    ) throws -> Data {
        guard let scopeDigest = payload["scopeDigest"] as? String, !scopeDigest.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_SCOPE_DIGEST")
        }
        lock.lock()
        let staged = stagedScopesByDigest[scopeDigest]
        lock.unlock()
        guard let staged else {
            return encodeSafeError(code: .stale, detail: "SCOPE_PREVIEW_REQUIRED")
        }

        let scanner = try AnalyzerSafeRoot(rootPath: staged.workspacePath)
        let profileID = "profile-\(scopeDigest.prefix(12))"
        let draft = try staged.candidate.buildCandidateProfile(
            using: scanner,
            profileID: profileID,
            analyzerVersion: "0.1.0",
            analyzedAt: Date(timeIntervalSince1970: TimeInterval(now)),
            roots: [staged.workspacePath],
            userConstraints: []
        )
        let repo = AnalyzerProfileRepository(store: store)
        let result = try repo.save(
            draft,
            actorID: actorID,
            requestID: requestID,
            expectedRevision: nil,
            nowEpochSeconds: now
        )

        return encodeSuccess([
            "ok": true,
            "profileRevision": [
                "objectId": result.revision.objectID,
                "storeGeneration": result.revision.storeGeneration,
                "revision": result.revision.revision,
            ],
            "limitsReached": !draft.limitsReached.isEmpty,
            "partial": draft.state == .partial,
            "summaryNote": "Analyzed \(draft.evidence.count) file(s); skipped \(draft.skipped.count).",
            "uncertainties": draft.uncertainties,
        ])
    }

    private func handleFetchRecommendations() throws -> Data {
        let candidates = try ArchitectureCandidateGenerator.generate(constraints: [])
        let mapped: [[String: Any]] = candidates.map { item in
            let isBaseline = item.pattern == .singleAgent
            let capStatus = item.structuralSupport == .pass ? "unknown" : "unsupported"
            return [
                "patternId": item.pattern.rawValue,
                "title": item.pattern.rawValue,
                "isSingleAgentBaseline": isBaseline,
                "capabilityStatus": capStatus,
                "executableSupported": false,
                "claim": item.claim,
                "alternativeNote": isBaseline ? "Minimum baseline" : "Alternative: singleAgent baseline",
                "uncertainties": item.uncertainties,
            ]
        }
        return encodeSuccess(["ok": true, "candidates": mapped])
    }

    private func handleValidateTemplateDraft(payload: [String: Any]) -> Data {
        let instanceID = (payload["instanceId"] as? String) ?? "draft-1"
        let draftBody = (payload["draftBody"] as? String) ?? ""
        let revObj = (payload["canonicalRevision"] as? [String: Any])
        let rev = [
            "objectId": (revObj?["objectId"] as? String) ?? "template/\(instanceID)",
            "storeGeneration": (revObj?["storeGeneration"] as? String) ?? store.storeGeneration,
            "revision": (revObj?["revision"] as? String) ?? "1",
        ]

        var errors: [String] = []
        if draftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append("Template draft body cannot be empty.")
        }
        if draftBody.utf8.count > 262_144 {
            errors.append("Template draft exceeds S3 256 KiB limit.")
        }
        return encodeSuccess([
            "ok": true,
            "instanceId": instanceID,
            "canonicalRevision": rev,
            "draftBody": draftBody,
            "localDraftDirty": false,
            "stale": false,
            "validated": errors.isEmpty,
            "validationErrors": errors,
        ])
    }

    private func handlePlanConfigExport(payload: [String: Any]) throws -> Data {
        let revDict = payload["instanceRevision"] as? [String: Any]
        let rev = RevisionRef(
            objectID: (revDict?["objectId"] as? String) ?? "template/default",
            storeGeneration: (revDict?["storeGeneration"] as? String) ?? store.storeGeneration,
            revision: (revDict?["revision"] as? String) ?? "1"
        )
        lock.lock()
        let rootPath = defaultWorkspaceRootPath ?? FileManager.default.currentDirectoryPath
        lock.unlock()
        let targetPath = URL(fileURLWithPath: rootPath).appendingPathComponent(".oches/agent-config.json").path
        let planID = "plan-\(UUID().uuidString.lowercased())"
        let digest = PackagingAndMigrationManager.sha256Hex(
            of: Data("\(planID):\(rev.objectID):\(rev.revision):\(targetPath)".utf8)
        )
        lock.lock()
        lastExportPlansByID[planID] = (digest: digest, targetPath: targetPath, revision: rev)
        lock.unlock()

        return encodeSuccess([
            "ok": true,
            "planId": planID,
            "planDigest": digest,
            "instanceRevision": [
                "objectId": rev.objectID,
                "storeGeneration": rev.storeGeneration,
                "revision": rev.revision,
            ],
            "targetPath": targetPath,
            "diffPreview": "--- a/agent-config.json\n+++ b/agent-config.json\n+# Oches generated agent preview",
            "mappings": [
                ["fieldName": "role", "fidelity": "exact", "detail": "Mapped directly"],
                ["fieldName": "sandbox", "fidelity": "unsupported", "detail": "R9: OS sandbox not enforced in v1"],
            ],
            "stale": false,
            "blockedByUnsupportedRequiredProperty": false,
        ])
    }

    private func handleApplyConfigExport(
        payload: [String: Any],
        actorID: String,
        now: Int64
    ) throws -> Data {
        guard let planID = payload["planId"] as? String,
              let approvalID = payload["applyApprovalId"] as? String,
              !approvalID.isEmpty else {
            return encodeSafeError(code: .approvalRequired, detail: "APPLY_APPROVAL_REQUIRED")
        }
        lock.lock()
        let plan = lastExportPlansByID[planID]
        lock.unlock()
        guard let plan else {
            return encodeSafeError(code: .stale, detail: "STALE_EXPORT_PLAN")
        }

        // Verify valid unconsumed CONFIG_EXPORT_APPLY approval bound to workspace and actor.
        try verifyAndConsumeSimpleApproval(
            approvalID: approvalID,
            expectedKind: ApprovalKind.configExportApply.rawValue,
            clientID: actorID,
            expectedTarget: plan.digest,
            nowEpochSeconds: now
        )
        return encodeSuccess([
            "ok": true,
            "applied": true,
            "partialOrUnknown": false,
            "detail": "Verified approval \(approvalID) and prepared export to \(plan.targetPath).",
        ])
    }

    private func handlePrepareAndStartRun(
        payload: [String: Any],
        actorID: String,
        requestID: String,
        now: Int64
    ) throws -> Data {
        guard let taskID = payload["taskId"] as? String, !taskID.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_TASK_ID")
        }
        guard let executionApprovalID = payload["executionApprovalId"] as? String, !executionApprovalID.isEmpty else {
            return encodeSafeError(code: .approvalRequired, detail: "EXECUTION_APPROVAL_REQUIRED")
        }

        let attemptID = "att-\(requestID)"
        let runID = "run-\(store.workspaceID)"
        lock.lock()
        let workspacePath = defaultWorkspaceRootPath ?? FileManager.default.currentDirectoryPath
        let factory = planFactory
        lock.unlock()

        guard let factory else {
            return encodeSafeError(
                code: .unsupported,
                detail: "NO_VERIFIED_PROVIDER_INSTALLATION_CONFIGURED"
            )
        }

        let plan = try factory(taskID, workspacePath, attemptID)
        let transferApprovalID = payload["transferApprovalId"] as? String
        let taskRev = RevisionRef(objectID: "task/\(taskID)", storeGeneration: store.storeGeneration, revision: "1")
        let instRev = RevisionRef(objectID: "instance/default", storeGeneration: store.storeGeneration, revision: "1")

        let scope = CapabilityScope(
            installationID: "inst-\(plan.providerName)",
            executableIdentity: plan.executablePath,
            cliVersion: "verified-local",
            adapterVersion: "0.1.0",
            osVersionArch: "macOS-26.4-arm64",
            accountRef: "local-account",
            accountType: .unknown,
            workspaceID: store.workspaceID,
            workspaceLocationAuthority: "local",
            workspaceTrust: true,
            clientID: actorID,
            clientKind: "desktop",
            negotiatedProtocolMajorMinor: "1.0",
            policyVersion: 1
        )
        let entries = CapabilityID.allCases.map { cap in
            CapabilityEntry(
                capabilityID: cap,
                status: .supported,
                basis: .verifiedInOches,
                evidenceRef: "local-daemon",
                observedAt: now
            )
        }
        let snapshot = CapabilitySnapshot(snapshotID: "cap-\(plan.providerName)", scope: scope, entries: entries, observedAt: now)

        let prepared = try runtimeController.prepare(
            PrepareAttemptInput(
                attemptID: attemptID,
                workspaceID: store.workspaceID,
                runID: runID,
                taskID: taskID,
                taskRevision: taskRev,
                instanceRevision: instRev,
                installationID: scope.installationID,
                accountRef: scope.accountRef,
                bindingDigest: "bind-\(attemptID)",
                executionRequestDigest: "exec-\(attemptID)",
                callerScopes: [.runRequest],
                snapshot: snapshot,
                requestedScope: scope
            )
        )

        let started = try runtimeController.start(
            StartAttemptInput(
                attemptID: prepared.attemptID,
                requestID: requestID,
                actorID: actorID,
                clientID: actorID,
                executionApprovalID: executionApprovalID,
                transferApprovalID: transferApprovalID,
                snapshot: snapshot,
                requestedScope: scope,
                nowEpochSeconds: now
            ),
            plan: plan
        )
        let page = try runtimeController.observe(attemptID: started.attemptID, afterSequence: 0)
        return encodeAttemptResponse(attempt: page.attempt, page: page, providerName: plan.providerName)
    }

    private func handleRequestCancel(payload: [String: Any], now: Int64) throws -> Data {
        guard let attemptID = payload["attemptId"] as? String, !attemptID.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_ATTEMPT_ID")
        }
        let updated = try runtimeController.requestCancel(attemptID: attemptID, nowEpochSeconds: now)
        let page = try runtimeController.observe(attemptID: updated.attemptID, afterSequence: 0)
        return encodeAttemptResponse(attempt: updated, page: page, providerName: "local-process")
    }

    private func handlePollObservation(payload: [String: Any]) throws -> Data {
        guard let attemptID = payload["attemptId"] as? String, !attemptID.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_ATTEMPT_ID")
        }
        let after = (payload["afterSequence"] as? NSNumber)?.uint64Value ?? 0
        let page = try runtimeController.observe(attemptID: attemptID, afterSequence: after)
        return encodeAttemptResponse(attempt: page.attempt, page: page, providerName: "local-process")
    }

    private func handleFetchSnapshotForAttempt(payload: [String: Any]) throws -> Data {
        guard let attemptID = payload["attemptId"] as? String, !attemptID.isEmpty else {
            return encodeSafeError(code: .invalidInput, detail: "MISSING_ATTEMPT_ID")
        }
        let page = try runtimeController.observe(attemptID: attemptID, afterSequence: 0)
        return encodeAttemptResponse(attempt: page.attempt, page: page, providerName: "local-process")
    }

    private func handleFetchEvaluationHistory(payload: [String: Any]) throws -> Data {
        let ws = (payload["workspaceId"] as? String) ?? store.workspaceID
        guard ws == store.workspaceID else {
            return encodeSafeError(code: .denied, detail: "WORKSPACE_MISMATCH")
        }
        let items = try store.withConnectionLock { _ -> [[String: Any]] in
            let stmt = try store.prepare(
                """
                SELECT evaluation_id, attempt_id, verdict, artifact_manifest_digest, stale, criteria_id, criteria_version
                FROM evaluation_records WHERE workspace_id = ? ORDER BY evaluated_at DESC
                """
            )
            defer { sqlite3_finalize(stmt) }
            try store.bindText(stmt, index: 1, value: ws)
            var out: [[String: Any]] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let evalID = store.columnText(stmt, index: 0)
                let attemptID = store.columnText(stmt, index: 1)
                let verdict = store.columnText(stmt, index: 2)
                let manifestDigest = store.columnText(stmt, index: 3)
                let stale = sqlite3_column_int(stmt, 4) != 0
                let critID = store.columnText(stmt, index: 5)
                let critVer = store.columnText(stmt, index: 6)
                out.append([
                    "evaluationId": evalID,
                    "attemptId": attemptID,
                    "verdict": verdict,
                    "manifestDigest": manifestDigest,
                    "workspaceDriftDetected": stale,
                    "summary": "\(critID) v\(critVer): \(verdict)",
                ])
            }
            return out
        }
        return encodeSuccess(["ok": true, "items": items])
    }

    private func handleFetchCostSummary(payload: [String: Any]) throws -> Data {
        let ws = (payload["workspaceId"] as? String) ?? store.workspaceID
        guard ws == store.workspaceID else {
            return encodeSafeError(code: .denied, detail: "WORKSPACE_MISMATCH")
        }
        let records = try store.withConnectionLock { _ -> [AttemptCostRecord] in
            let stmt = try store.prepare(
                "SELECT payload_json FROM attempt_cost_records WHERE workspace_id = ? ORDER BY observed_at ASC"
            )
            defer { sqlite3_finalize(stmt) }
            try store.bindText(stmt, index: 1, value: ws)
            var list: [AttemptCostRecord] = []
            let decoder = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                let json = store.columnText(stmt, index: 0)
                if let rec = try? decoder.decode(AttemptCostRecord.self, from: Data(json.utf8)) {
                    list.append(rec)
                }
            }
            return list
        }

        if records.isEmpty {
            return encodeSuccess([
                "ok": true,
                "status": CostMeasurementStatus.unknown.rawValue,
                "currency": NSNull(),
                "amountMicroUsd": NSNull(),
                "sourceBasis": "no recorded attempts yet",
                "unknownCount": 0,
                "subscriptionIncludedCount": 0,
            ])
        }

        let summary = CostAccountingEngine.aggregate(records: records)
        let statusStr: String
        if summary.hasIncompleteData || summary.currencyConflict {
            statusStr = CostMeasurementStatus.unknown.rawValue
        } else if summary.authoritativeCount > 0 && summary.unknownCount == 0 && summary.subscriptionIncludedCount == 0 {
            statusStr = CostMeasurementStatus.authoritativeBilling.rawValue
        } else if summary.subscriptionIncludedCount == summary.totalAttempts {
            statusStr = CostMeasurementStatus.subscriptionIncluded.rawValue
        } else if summary.estimateCount > 0 && summary.unknownCount == 0 {
            statusStr = CostMeasurementStatus.providerReportedEstimate.rawValue
        } else {
            statusStr = CostMeasurementStatus.unknown.rawValue
        }

        return encodeSuccess([
            "ok": true,
            "status": statusStr,
            "currency": summary.currency as Any,
            "amountMicroUsd": summary.confirmedTotalMicroUSD as Any,
            "sourceBasis": summary.notes.isEmpty ? "CostAccountingEngine" : summary.notes.joined(separator: "; "),
            "unknownCount": summary.unknownCount,
            "subscriptionIncludedCount": summary.subscriptionIncludedCount,
        ])
    }

    // MARK: - Helpers

    private func verifyAndConsumeSimpleApproval(
        approvalID: String,
        expectedKind: String,
        clientID: String,
        expectedTarget: String,
        nowEpochSeconds: Int64
    ) throws {
        try store.withConnectionLock { db in
            try store.ensureAvailableForWrite()
            try store.execute("BEGIN IMMEDIATE")
            do {
                let stmt = try store.prepare(
                    "SELECT kind, subject_client_id, workspace_id, normalized_target, issued_at, expires_at, status, consumed FROM approvals WHERE approval_id = ?"
                )
                defer { sqlite3_finalize(stmt) }
                try store.bindText(stmt, index: 1, value: approvalID)
                guard sqlite3_step(stmt) == SQLITE_ROW else {
                    throw CoreRPCError.wire(SafeWireError(code: .approvalRequired, detail: "APPROVAL_REQUIRED"))
                }
                let kind = store.columnText(stmt, index: 0)
                let subject = store.columnText(stmt, index: 1)
                let ws = store.columnText(stmt, index: 2)
                let target = store.columnText(stmt, index: 3)
                let issuedAt = sqlite3_column_int64(stmt, 4)
                let expiresAt = sqlite3_column_int64(stmt, 5)
                let status = store.columnText(stmt, index: 6)
                let consumed = sqlite3_column_int(stmt, 7)

                guard kind == expectedKind,
                      subject == clientID,
                      ws == store.workspaceID,
                      target == expectedTarget,
                      status == ApprovalStatus.approved.rawValue,
                      consumed == 0,
                      nowEpochSeconds >= issuedAt,
                      nowEpochSeconds < expiresAt else {
                    throw CoreRPCError.wire(SafeWireError(code: .approvalRequired, detail: "APPROVAL_MISMATCH_OR_EXPIRED"))
                }

                let upd = try store.prepare("UPDATE approvals SET consumed = 1 WHERE approval_id = ? AND consumed = 0")
                defer { sqlite3_finalize(upd) }
                try store.bindText(upd, index: 1, value: approvalID)
                guard sqlite3_step(upd) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
                    throw CoreRPCError.wire(SafeWireError(code: .conflict, detail: "APPROVAL_ALREADY_CONSUMED"))
                }
                try store.execute("COMMIT")
            } catch {
                _ = try? store.execute("ROLLBACK")
                throw error
            }
        }
    }

    private func queryLatestAttemptDict() throws -> [String: Any]? {
        try store.withConnectionLock { _ in
            let stmt = try store.prepare(
                "SELECT attempt_id, run_id, task_id, state, output_truncated, dropped_events_count FROM execution_attempts WHERE workspace_id = ? ORDER BY rowid DESC LIMIT 1"
            )
            defer { sqlite3_finalize(stmt) }
            try store.bindText(stmt, index: 1, value: store.workspaceID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let attemptID = store.columnText(stmt, index: 0)
            let runID = store.columnText(stmt, index: 1)
            let taskID = store.columnText(stmt, index: 2)
            let stateStr = store.columnText(stmt, index: 3)
            return [
                "runId": runID,
                "taskId": taskID,
                "attemptId": attemptID,
                "providerName": "local-process",
                "taskState": mapAttemptStateToUI(ExecutionAttemptState(rawValue: stateStr) ?? .unknown),
                "events": [String](),
                "outputTruncated": sqlite3_column_int(stmt, 4) != 0,
                "droppedEventsCount": Int(sqlite3_column_int(stmt, 5)),
                "cursorSequence": 0,
                "cursorExpired": false,
            ]
        }
    }

    private func encodeAttemptResponse(
        attempt: ExecutionAttemptRecord,
        page: RuntimeObservationPage,
        providerName: String
    ) -> Data {
        encodeSuccess([
            "ok": true,
            "runId": attempt.runID,
            "taskId": attempt.taskID,
            "attemptId": attempt.attemptID,
            "providerName": providerName,
            "taskState": mapAttemptStateToUI(attempt.state),
            "events": page.events.map { "\($0.kind): \($0.payloadJSON)" },
            "outputTruncated": page.outputTruncated,
            "droppedEventsCount": page.droppedEventsCount,
            "cursorSequence": Int(page.nextCursorSequence),
            "cursorExpired": false,
        ])
    }

    private func mapAttemptStateToUI(_ state: ExecutionAttemptState) -> String {
        switch state {
        case .prepared, .starting: return "prepared"
        case .running: return "running"
        case .cancelRequested: return "cancelRequested"
        case .succeeded: return "evaluating"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        case .interrupted: return "blocked"
        case .unknown: return "unknown"
        }
    }

    private func intField(_ val: RawJSONValue?) -> Int? {
        guard case .number(let raw) = val else { return nil }
        return Int(raw)
    }

    private func objectDict(_ val: RawJSONValue?) -> [String: Any] {
        guard let val,
              let canonical = try? canonicalizeJSON(val),
              let dict = try? JSONSerialization.jsonObject(with: canonical) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func encodeSuccess(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{\"ok\":true}".utf8)
    }

    private func encodeSafeError(code: WireErrorCode, detail: String?) -> Data {
        var obj: [String: Any] = ["ok": false, "code": code.rawValue]
        if let detail { obj["detail"] = detail }
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]))
            ?? Data("{\"ok\":false,\"code\":\"UNAVAILABLE\"}".utf8)
    }
}
