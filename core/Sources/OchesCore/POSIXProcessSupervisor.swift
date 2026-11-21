import Darwin
import Foundation

public enum DarwinProcessIntrospector {
    /// Reads the kernel process start timestamp (`proc_bsdinfo.pbi_start_tvsec`/`usec`) so a
    /// recycled PID never matches a previous process identity (`R7`).
    public static func currentStartToken(forPID pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let copied = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard copied == size else { return nil }
        // Zombie processes (`SZOMB == 5`) are already terminated.
        guard info.pbi_status != 5 else { return nil }
        return "darwin-\(pid)-\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }

    public static func isSameLiveProcess(_ expected: ProcessIdentity) -> Bool {
        guard let currentToken = currentStartToken(forPID: expected.pid) else {
            return false
        }
        return currentToken == expected.processStartToken
    }
}

public enum RuntimeOutputRedactor {
    private static let patterns: [NSRegularExpression] = {
        let specs = [
            #"sk-[A-Za-z0-9_-]{8,}"#,
            #"Bearer\s+[A-Za-z0-9._-]{8,}"#,
            #"(?i)\b(api_key|apikey|token|secret|password)\s*[:=]\s*[^\s"';,]+"#,
        ]
        return specs.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// Masks common secret token patterns in normalized output events; callers must still
    /// advertise that pattern detection is incomplete (`R8`).
    public static func redact(_ input: String) -> (text: String, applied: Bool) {
        var current = input
        var changed = false
        for regex in patterns {
            let fullRange = NSRange(current.startIndex..<current.endIndex, in: current)
            if regex.firstMatch(in: current, range: fullRange) != nil {
                changed = true
                current = regex.stringByReplacingMatches(
                    in: current,
                    range: fullRange,
                    withTemplate: "[REDACTED_SECRET]"
                )
            }
        }
        return (current, changed)
    }
}

public enum POSIXProcessError: Error, Sendable, Equatable {
    case invalidExecutable(String)
    case invalidWorkingDirectory(String)
    case startFailed(String)
}

public final class POSIXProcessSupervisor: @unchecked Sendable {
    private final class SupervisedEntry: @unchecked Sendable {
        let process: Process
        let identity: ProcessIdentity
        let doneSemaphore = DispatchSemaphore(value: 0)
        var timeoutTimer: DispatchSourceTimer?
        var cancelRequested = false
        var wallClockExceeded = false
        var capturedBytes = 0
        var droppedChunks = 0
        var truncated = false
        var terminalEvent: RuntimeObservationEvent?

        init(process: Process, identity: ProcessIdentity) {
            self.process = process
            self.identity = identity
        }
    }

    private let lock = NSLock()
    private var activeEntries: [String: SupervisedEntry] = [:]

    public init() {}

    public func launch(
        attemptID: String,
        plan: ProviderInvocationPlan,
        maxOutputBytes: Int = 262_144,
        onOutputChunk: @escaping @Sendable (_ stream: String, _ redactedText: String, _ redactionApplied: Bool, _ truncated: Bool, _ droppedCount: Int) -> Void,
        onExit: @escaping @Sendable (_ identity: ProcessIdentity, _ event: RuntimeObservationEvent, _ exitCode: Int32) -> Void
    ) throws -> ProcessIdentity {
        guard plan.executablePath.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: plan.executablePath) else {
            throw POSIXProcessError.invalidExecutable(plan.executablePath)
        }
        var isDir: ObjCBool = false
        guard !plan.workingDirectory.isEmpty,
              FileManager.default.fileExists(atPath: plan.workingDirectory, isDirectory: &isDir),
              isDir.boolValue else {
            throw POSIXProcessError.invalidWorkingDirectory(plan.workingDirectory)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.arguments = plan.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: plan.workingDirectory, isDirectory: true)
        // Strict environment allowlist isolation (never inherit ambient secrets).
        process.environment = plan.environmentAllowlist

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // Prevent interactive stdin hangs on headless child runs.
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw POSIXProcessError.startFailed(error.localizedDescription)
        }

        let pid = process.processIdentifier
        let startToken = DarwinProcessIntrospector.currentStartToken(forPID: pid)
            ?? "darwin-fallback-\(pid)-\(UUID().uuidString.lowercased())"
        let identity = ProcessIdentity(pid: pid, processStartToken: startToken, attemptID: attemptID)
        let entry = SupervisedEntry(process: process, identity: identity)

        lock.lock()
        activeEntries[attemptID] = entry
        lock.unlock()

        func installReader(_ handle: FileHandle, streamName: String) {
            handle.readabilityHandler = { [weak self] fh in
                let data = fh.availableData
                if data.isEmpty {
                    fh.readabilityHandler = nil
                    return
                }
                guard let self else { return }
                let rawString = String(decoding: data, as: UTF8.self)
                let (masked, applied) = RuntimeOutputRedactor.redact(rawString)

                var shouldTruncate = false
                var dropped = 0
                var allowedText = masked

                self.lock.lock()
                if entry.capturedBytes >= maxOutputBytes {
                    entry.truncated = true
                    entry.droppedChunks += 1
                    shouldTruncate = true
                    dropped = entry.droppedChunks
                    allowedText = ""
                } else {
                    let remaining = maxOutputBytes - entry.capturedBytes
                    let utf8 = Data(masked.utf8)
                    if utf8.count > remaining {
                        allowedText = String(decoding: utf8.prefix(remaining), as: UTF8.self)
                        entry.capturedBytes = maxOutputBytes
                        entry.truncated = true
                        entry.droppedChunks += 1
                    } else {
                        entry.capturedBytes += utf8.count
                    }
                    shouldTruncate = entry.truncated
                    dropped = entry.droppedChunks
                }
                self.lock.unlock()

                if !allowedText.isEmpty || shouldTruncate {
                    onOutputChunk(streamName, allowedText, applied, shouldTruncate, dropped)
                }
            }
        }

        installReader(stdoutPipe.fileHandleForReading, streamName: "stdout")
        installReader(stderrPipe.fileHandleForReading, streamName: "stderr")

        // Enforce R2 wall-clock ceiling cleanly on a dedicated DispatchSourceTimer.
        if plan.wallClockLimitSeconds > 0 {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + .seconds(Int(min(plan.wallClockLimitSeconds, 86_400))))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                var targetIdentity: ProcessIdentity?
                self.lock.lock()
                if entry.terminalEvent == nil {
                    entry.wallClockExceeded = true
                    targetIdentity = entry.identity
                }
                self.lock.unlock()
                if let targetIdentity, DarwinProcessIntrospector.isSameLiveProcess(targetIdentity) {
                    _ = Darwin.kill(targetIdentity.pid, SIGTERM)
                }
            }
            entry.timeoutTimer = timer
            timer.resume()
        }

        process.terminationHandler = { [weak self] proc in
            // Flush any trailing pipe bytes synchronously before closing handlers.
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            for (fh, name) in [(stdoutPipe.fileHandleForReading, "stdout"), (stderrPipe.fileHandleForReading, "stderr")] {
                let tail = fh.readDataToEndOfFile()
                if !tail.isEmpty {
                    let (masked, applied) = RuntimeOutputRedactor.redact(String(decoding: tail, as: UTF8.self))
                    self?.lock.lock()
                    let truncated = entry.truncated
                    let dropped = entry.droppedChunks
                    self?.lock.unlock()
                    onOutputChunk(name, masked, applied, truncated, dropped)
                }
                try? fh.close()
            }
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()

            guard let self else { return }
            self.lock.lock()
            entry.timeoutTimer?.cancel()
            entry.timeoutTimer = nil
            let wallExceeded = entry.wallClockExceeded
            let cancelReq = entry.cancelRequested
            let status = proc.terminationStatus
            let reason = proc.terminationReason
            let event: RuntimeObservationEvent
            if wallExceeded {
                event = .interruptionConfirmed
            } else if reason == .exit && status == 0 {
                // Normal exit winning a cancel race transitions to exit evaluation, never Cancelled.
                event = .normalExitConfirmed
            } else if cancelReq && (reason == .uncaughtSignal || status == 15 || status == 130 || status == 143) {
                event = .cancelExitConfirmed
            } else {
                event = .failureConfirmed
            }
            entry.terminalEvent = event
            entry.doneSemaphore.signal()
            self.lock.unlock()

            onExit(identity, event, status)
        }

        return identity
    }

    /// Sends a real POSIX signal only if kernel PID + start-time token still match (`R7`).
    @discardableResult
    public func requestCancel(
        attemptID: String,
        expected: ProcessIdentity,
        signal: Int32 = SIGTERM
    ) -> Bool {
        lock.lock()
        if let entry = activeEntries[attemptID] {
            guard entry.identity == expected else {
                lock.unlock()
                return false
            }
            entry.cancelRequested = true
        }
        lock.unlock()

        guard DarwinProcessIntrospector.isSameLiveProcess(expected) else {
            return false
        }
        return Darwin.kill(expected.pid, signal) == 0
    }

    public func waitForExit(attemptID: String, timeoutSeconds: TimeInterval = 5.0) -> RuntimeObservationEvent? {
        lock.lock()
        let entry = activeEntries[attemptID]
        lock.unlock()
        guard let entry else { return nil }
        _ = entry.doneSemaphore.wait(timeout: .now() + timeoutSeconds)
        lock.lock()
        defer { lock.unlock() }
        return entry.terminalEvent
    }
}

public final class LiveRuntimeSessionController: @unchecked Sendable {
    public let store: SQLiteStore
    public let gate: RuntimePrepareAndStartGate
    public let supervisor: POSIXProcessSupervisor

    public init(
        store: SQLiteStore,
        gate: RuntimePrepareAndStartGate,
        supervisor: POSIXProcessSupervisor = POSIXProcessSupervisor()
    ) {
        self.store = store
        self.gate = gate
        self.supervisor = supervisor
    }

    public func prepare(_ input: PrepareAttemptInput) throws -> ExecutionAttemptRecord {
        try gate.prepare(input)
    }

    public func start(
        _ input: StartAttemptInput,
        plan: ProviderInvocationPlan
    ) throws -> ExecutionAttemptRecord {
        let (_, shouldSpawn) = try gate.commitPreSpawnStart(input)
        guard shouldSpawn else {
            return try gate.fetchAttempt(attemptID: input.attemptID)
        }

        let attemptID = input.attemptID
        do {
            let identity = try supervisor.launch(
                attemptID: attemptID,
                plan: plan,
                onOutputChunk: { [gate] stream, redactedText, redactionApplied, truncated, dropped in
                    let payloadObj: [String: Any] = [
                        "stream": stream,
                        "text": redactedText,
                        "redactionApplied": redactionApplied,
                        "redactionIncompleteNotice": plan.redactionIncompleteNotice,
                    ]
                    let payloadJSON: String
                    if let data = try? JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys]),
                       let str = String(data: data, encoding: .utf8) {
                        payloadJSON = str
                    } else {
                        payloadJSON = "{}"
                    }
                    try? gate.appendRuntimeEventChunk(
                        attemptID: attemptID,
                        eventID: "rt-out-\(UUID().uuidString.lowercased())",
                        kind: "output.\(stream)",
                        payloadJSON: payloadJSON,
                        observedAt: Int64(Date().timeIntervalSince1970),
                        outputTruncated: truncated,
                        droppedEventsCount: dropped
                    )
                },
                onExit: { [gate] identity, event, _ in
                    try? gate.applyObservedTransition(
                        attemptID: attemptID,
                        event: event,
                        pid: identity.pid,
                        token: identity.processStartToken,
                        nowEpochSeconds: Int64(Date().timeIntervalSince1970)
                    )
                }
            )
            try gate.applyObservedTransition(
                attemptID: attemptID,
                event: .spawnConfirmed,
                pid: identity.pid,
                token: identity.processStartToken,
                nowEpochSeconds: input.nowEpochSeconds
            )
        } catch {
            try? gate.applyObservedTransition(
                attemptID: attemptID,
                event: .startFailureConfirmed,
                pid: nil,
                token: nil,
                nowEpochSeconds: input.nowEpochSeconds
            )
            throw error
        }

        return try gate.fetchAttempt(attemptID: attemptID)
    }

    public func requestCancel(
        attemptID: String,
        signal: Int32 = SIGTERM,
        nowEpochSeconds: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> ExecutionAttemptRecord {
        let current = try gate.fetchAttempt(attemptID: attemptID)
        if current.state == .prepared {
            try gate.applyObservedTransition(
                attemptID: attemptID,
                event: .cancelBeforeSpawn,
                pid: nil,
                token: nil,
                nowEpochSeconds: nowEpochSeconds
            )
            return try gate.fetchAttempt(attemptID: attemptID)
        }

        if current.state != .cancelRequested {
            try gate.applyObservedTransition(
                attemptID: attemptID,
                event: .cancelRequested,
                pid: current.pid,
                token: current.processStartToken,
                nowEpochSeconds: nowEpochSeconds
            )
        }

        if let pid = current.pid, let token = current.processStartToken {
            let expected = ProcessIdentity(pid: pid, processStartToken: token, attemptID: attemptID)
            _ = supervisor.requestCancel(attemptID: attemptID, expected: expected, signal: signal)
        }
        return try gate.fetchAttempt(attemptID: attemptID)
    }

    public func observe(attemptID: String, afterSequence: UInt64 = 0) throws -> RuntimeObservationPage {
        try gate.observeRuntimeEvents(attemptID: attemptID, afterSequence: afterSequence)
    }
}
