import Foundation
import XCTest
@testable import OchesCore

final class CoreRPCAndDaemonTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try makeTempDirectory("core-rpc-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testRPCDispatcherAuthGateProtocolVersionAndRealWorkspaceAnalysis() throws {
        let wsDir = tempDir.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
        try Data("print('hello')\n".utf8).write(to: wsDir.appendingPathComponent("app.py"))
        try Data("SECRET_KEY=topsecret\n".utf8).write(to: wsDir.appendingPathComponent(".env"))

        let dbPath = tempDir.appendingPathComponent("core.sqlite").path
        let store = try SQLiteStore(path: dbPath, workspaceID: "ws-rpc")
        let dispatcher = try CoreRPCDispatcher(store: store, workspaceRootPath: wsDir.path)

        // 1. Unauthenticated peer rejected outside hello/bootstrap
        let unauthReq = Data("""
        {"protocolMajor":1,"protocolMinor":0,"requestId":"r1","operation":"previewScope","payload":{"workspacePath":"\(wsDir.path)"}}
        """.utf8)
        let unauthResp = try JSONSerialization.jsonObject(
            with: dispatcher.dispatch(requestData: unauthReq, peer: .unauthenticated)
        ) as? [String: Any]
        XCTAssertEqual(unauthResp?["ok"] as? Bool, false)
        XCTAssertEqual(unauthResp?["code"] as? String, "DENIED")

        // 2. Hello works pre-auth & incompatible major version rejects
        let badVerReq = Data("""
        {"protocolMajor":2,"protocolMinor":0,"requestId":"r2","operation":"hello","payload":{}}
        """.utf8)
        let badVerResp = try JSONSerialization.jsonObject(
            with: dispatcher.dispatch(requestData: badVerReq, peer: .unauthenticated)
        ) as? [String: Any]
        XCTAssertEqual(badVerResp?["ok"] as? Bool, false)
        XCTAssertEqual(badVerResp?["code"] as? String, "UNSUPPORTED")

        // 3. Authenticated Desktop XPC peer executes previewScope -> analyzeWorkspace -> fetchRecommendations -> fetchCostSummary
        let peer = CorePeerAuthorization.verifiedDistributionXPC(
            teamID: "TEAM123456",
            signingIdentifier: "com.oches.desktop",
            effectiveUID: getuid()
        )
        let previewReq = try JSONSerialization.data(withJSONObject: [
            "protocolMajor": 1,
            "protocolMinor": 0,
            "requestId": "req-prev",
            "operation": "previewScope",
            "payload": ["workspacePath": wsDir.path],
        ])
        let previewResp = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: dispatcher.dispatch(requestData: previewReq, peer: peer)) as? [String: Any]
        )
        XCTAssertEqual(previewResp["ok"] as? Bool, true)
        XCTAssertEqual(previewResp["includedFileCount"] as? Int, 1) // .env excluded!
        let digest = try XCTUnwrap(previewResp["scopeDigest"] as? String)

        let analyzeReq = try JSONSerialization.data(withJSONObject: [
            "protocolMajor": 1,
            "protocolMinor": 0,
            "requestId": "req-anl",
            "operation": "analyzeWorkspace",
            "payload": ["scopeDigest": digest],
        ])
        let analyzeResp = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: dispatcher.dispatch(requestData: analyzeReq, peer: peer)) as? [String: Any]
        )
        XCTAssertEqual(analyzeResp["ok"] as? Bool, true)
        XCTAssertEqual(analyzeResp["partial"] as? Bool, false)

        let recReq = Data("""
        {"protocolMajor":1,"protocolMinor":0,"requestId":"req-rec","operation":"fetchRecommendations","payload":{}}
        """.utf8)
        let recResp = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: dispatcher.dispatch(requestData: recReq, peer: peer)) as? [String: Any]
        )
        XCTAssertEqual(recResp["ok"] as? Bool, true)
        let cands = try XCTUnwrap(recResp["candidates"] as? [[String: Any]])
        XCTAssertEqual(cands.count, 6)
        XCTAssertTrue(cands.contains(where: { ($0["isSingleAgentBaseline"] as? Bool) == true }))

        let costReq = Data("""
        {"protocolMajor":1,"protocolMinor":0,"requestId":"req-cost","operation":"fetchCostSummary","payload":{"workspaceId":"ws-rpc"}}
        """.utf8)
        let costResp = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: dispatcher.dispatch(requestData: costReq, peer: peer)) as? [String: Any]
        )
        XCTAssertEqual(costResp["status"] as? String, "UNKNOWN")
        XCTAssertTrue(costResp["amountMicroUsd"] is NSNull)
    }

    func testXPCListenerDelegateRejectsEmptyIdentityAndWorksOverAnonymousXPC() throws {
        let store = try SQLiteStore(path: tempDir.appendingPathComponent("xpc.sqlite").path, workspaceID: "ws-xpc")
        let dispatcher = try CoreRPCDispatcher(store: store)
        XCTAssertThrowsError(try CoreXPCListenerDelegate(
            dispatcher: dispatcher,
            expectedTeamID: "",
            expectedSigningIdentifier: "com.oches.desktop"
        ))

        let delegate = try CoreXPCListenerDelegate(
            dispatcher: dispatcher,
            expectedTeamID: "TEAM123456",
            expectedSigningIdentifier: "com.oches.desktop",
            expectedUID: getuid()
        )
        XCTAssertEqual(
            delegate.requirement.xpcRequirementString,
            "anchor apple generic and identifier \"com.oches.desktop\" and certificate leaf[subject.OU] = \"TEAM123456\""
        )
    }

    func testExecutableDaemonSelfCheckAndStdioNativeHost() throws {
        // Locate built oches-core-daemon alongside the XCTest bundle / build directory
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let daemonURL = packageRoot.appendingPathComponent(".build/debug/oches-core-daemon")
        guard FileManager.default.isExecutableFile(atPath: daemonURL.path) else {
            throw XCTSkip("oches-core-daemon binary not yet built at \(daemonURL.path)")
        }

        // 1. --self-check
        let checkProc = Process()
        checkProc.executableURL = daemonURL
        checkProc.arguments = ["--self-check"]
        let checkOut = Pipe()
        checkProc.standardOutput = checkOut
        try checkProc.run()
        checkProc.waitUntilExit()
        XCTAssertEqual(checkProc.terminationStatus, 0)
        let checkJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: checkOut.fileHandleForReading.readDataToEndOfFile()) as? [String: Any]
        )
        XCTAssertEqual(checkJSON["ok"] as? Bool, true)
        XCTAssertEqual(checkJSON["binary"] as? String, "oches-core-daemon")

        // 2. --mode stdio-native-host framed ping + valid origin
        let manifestURL = tempDir.appendingPathComponent("host.json")
        let allowedOrigin = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/"
        let manifest = NativeMessagingManifestSpec(
            name: "com.oches.builder.host",
            description: "Host",
            path: daemonURL.path,
            allowedOrigins: [allowedOrigin]
        )
        try (try manifest.encodeCanonicalJSON()).write(to: manifestURL)

        let hostProc = Process()
        hostProc.executableURL = daemonURL
        hostProc.arguments = ["--mode", "stdio-native-host", "--manifest", manifestURL.path, allowedOrigin]
        let inPipe = Pipe()
        let outPipe = Pipe()
        hostProc.standardInput = inPipe
        hostProc.standardOutput = outPipe
        try hostProc.run()

        let pingFrame = try NativeMessagingFraming.encodeFrame(Data("{\"op\":\"ping\"}".utf8))
        inPipe.fileHandleForWriting.write(pingFrame)
        try inPipe.fileHandleForWriting.close()
        hostProc.waitUntilExit()
        XCTAssertEqual(hostProc.terminationStatus, 0)

        var replyBuf = outPipe.fileHandleForReading.readDataToEndOfFile()
        let decoded = try XCTUnwrap(try NativeMessagingFraming.decodeNextFrame(from: &replyBuf))
        let pong = try XCTUnwrap(try JSONSerialization.jsonObject(with: decoded) as? [String: Any])
        XCTAssertEqual(pong["ok"] as? Bool, true)
        XCTAssertEqual(pong["op"] as? String, "pong")
        XCTAssertEqual(pong["callerOrigin"] as? String, allowedOrigin)
        XCTAssertEqual(pong["trustLevel"] as? String, "USER_ENROLLED_KEY")
    }
}
