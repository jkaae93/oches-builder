import Foundation
import OchesCore

private func argValue(after flag: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

private func printJSONError(_ message: String) {
    let payload: [String: Any] = ["ok": false, "error": message]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        FileHandle.standardError.write(Data((str + "\n").utf8))
    }
}

private func runSelfCheck() -> Int32 {
    let info: [String: Any] = [
        "ok": true,
        "binary": "oches-core-daemon",
        "protocolMajor": Int(CoreRPCDispatcher.supportedOffer.major),
        "protocolMinMinor": Int(CoreRPCDispatcher.supportedOffer.minimumMinor),
        "protocolMaxMinor": Int(CoreRPCDispatcher.supportedOffer.maximumMinor),
        "schemaVersion": Int(SQLiteStore.currentSchemaVersion),
        "capabilities": Array(CoreRPCDispatcher.supportedOffer.capabilities).sorted(),
        "modes": ["xpc", "stdio-native-host", "self-check"],
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys, .prettyPrinted]) else {
        return 1
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    return 0
}

private func runXPCMode(args: [String]) -> Int32 {
    guard let serviceName = argValue(after: "--service-name", in: args),
          let teamID = argValue(after: "--expected-team-id", in: args),
          let clientSigningID = argValue(after: "--expected-client-id", in: args),
          let workspaceID = argValue(after: "--workspace-id", in: args),
          let dbPath = argValue(after: "--db-path", in: args) else {
        printJSONError("xpc mode requires --service-name, --expected-team-id, --expected-client-id, --workspace-id, --db-path")
        return 2
    }

    do {
        let store = try SQLiteStore(path: dbPath, workspaceID: workspaceID)
        let dispatcher = try CoreRPCDispatcher(
            store: store,
            workspaceRootPath: argValue(after: "--workspace-root", in: args)
        )
        let delegate = try CoreXPCListenerDelegate(
            dispatcher: dispatcher,
            expectedTeamID: teamID,
            expectedSigningIdentifier: clientSigningID
        )
        let listener = NSXPCListener(machServiceName: serviceName)
        listener.delegate = delegate
        listener.resume()
        RunLoop.current.run()
        return 0
    } catch {
        printJSONError("failed starting XPC daemon: \(error)")
        return 1
    }
}

private func extractPositionalArgs(from args: [String], valueFlags: Set<String>) -> [String] {
    guard !args.isEmpty else { return [] }
    var result: [String] = [args[0]]
    var i = 1
    while i < args.count {
        let current = args[i]
        if valueFlags.contains(current) {
            i += 2
            continue
        }
        if !current.hasPrefix("--") {
            result.append(current)
        }
        i += 1
    }
    return result
}

private func runStdioNativeHostMode(args: [String]) -> Int32 {
    guard let manifestPath = argValue(after: "--manifest", in: args) else {
        printJSONError("stdio-native-host mode requires --manifest <path>")
        return 2
    }
    let callerArgs = extractPositionalArgs(
        from: args,
        valueFlags: ["--mode", "--manifest", "--workspace-id", "--db-path"]
    )
    let manifestData: Data
    let manifestSpec: NativeMessagingManifestSpec
    let bridge: NativeMessagingHostBridge
    do {
        manifestData = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        manifestSpec = try NativeMessagingManifestSpec.parseAndValidate(jsonData: manifestData)
        bridge = try NativeMessagingHostBridge(manifest: manifestSpec)
        _ = try bridge.openPort(arguments: callerArgs)
    } catch {
        printJSONError("native host startup rejected: \(error)")
        return 3
    }

    let stdinHandle = FileHandle.standardInput
    let stdoutHandle = FileHandle.standardOutput

    while true {
        let chunk = stdinHandle.availableData
        if chunk.isEmpty {
            bridge.closePort()
            return 0
        }
        do {
            let messages = try bridge.receiveChunk(chunk)
            for msg in messages {
                let op: String
                if case .string(let s) = msg["op"] { op = s } else { op = "" }
                let replyObj: [String: Any]
                if op == "ping" {
                    replyObj = [
                        "ok": true,
                        "op": "pong",
                        "callerOrigin": bridge.activeVerification?.verifiedOrigin ?? "",
                        "trustLevel": ClientTrustLevel.userEnrolledKey.rawValue,
                    ]
                } else if op == "bootstrap" {
                    replyObj = [
                        "ok": true,
                        "op": "bootstrap",
                        "protocolMajor": 1,
                        "protocolMinor": 0,
                        "schemaVersion": Int(SQLiteStore.currentSchemaVersion),
                    ]
                } else {
                    replyObj = [
                        "ok": false,
                        "code": "UNSUPPORTED",
                        "detail": "NOISE_CHANNEL_REQUIRED",
                    ]
                }
                let jsonData = try JSONSerialization.data(withJSONObject: replyObj, options: [.sortedKeys])
                let framed = try NativeMessagingFraming.encodeFrame(jsonData)
                stdoutHandle.write(framed)
            }
        } catch {
            let errObj: [String: Any] = ["ok": false, "code": "DENIED", "detail": "\(error)"]
            if let data = try? JSONSerialization.data(withJSONObject: errObj, options: [.sortedKeys]),
               let framed = try? NativeMessagingFraming.encodeFrame(data) {
                stdoutHandle.write(framed)
            }
            bridge.closePort()
            return 4
        }
    }
}

let args = CommandLine.arguments
if args.contains("--self-check") {
    exit(runSelfCheck())
} else if let mode = argValue(after: "--mode", in: args), mode == "xpc" {
    exit(runXPCMode(args: args))
} else if let mode = argValue(after: "--mode", in: args), mode == "stdio-native-host" {
    exit(runStdioNativeHostMode(args: args))
} else {
    printJSONError("usage: oches-core-daemon --self-check | --mode xpc ... | --mode stdio-native-host ...")
    exit(2)
}
