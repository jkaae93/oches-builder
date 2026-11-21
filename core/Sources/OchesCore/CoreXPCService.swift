import Foundation

@objc public protocol OchesCoreXPCProtocol {
    func readiness(withReply reply: @escaping (String) -> Void)
    func dispatchJSON(_ requestJSON: Data, withReply reply: @escaping (Data) -> Void)
}

private final class CoreXPCExportedObject: NSObject, OchesCoreXPCProtocol {
    private let dispatcher: CoreRPCDispatcher
    private let peer: CorePeerAuthorization

    init(dispatcher: CoreRPCDispatcher, peer: CorePeerAuthorization) {
        self.dispatcher = dispatcher
        self.peer = peer
    }

    func readiness(withReply reply: @escaping (String) -> Void) {
        reply("ready")
    }

    func dispatchJSON(_ requestJSON: Data, withReply reply: @escaping (Data) -> Void) {
        let response = dispatcher.dispatch(requestData: requestJSON, peer: peer)
        reply(response)
    }
}

public final class CoreXPCListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    public let dispatcher: CoreRPCDispatcher
    public let expectedUID: uid_t
    public let requirement: PeerIdentityRequirement

    public init(
        dispatcher: CoreRPCDispatcher,
        expectedTeamID: String,
        expectedSigningIdentifier: String,
        expectedUID: uid_t = getuid()
    ) throws {
        guard Self.isValidSigningToken(expectedTeamID),
              Self.isValidSigningToken(expectedSigningIdentifier) else {
            throw XPCIdentityError.emptyIdentityClaim
        }
        self.dispatcher = dispatcher
        self.expectedUID = expectedUID
        self.requirement = PeerIdentityRequirement(
            expectedTeamID: expectedTeamID,
            expectedSigningIdentifier: expectedSigningIdentifier
        )
        super.init()
    }

    public static func isValidSigningToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (48...57).contains(byte)
                || (65...90).contains(byte)
                || (97...122).contains(byte)
                || byte == 45
                || byte == 46
                || byte == 95
        }
    }

    public func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard newConnection.effectiveUserIdentifier == expectedUID else {
            return false
        }
        guard #available(macOS 13.0, *) else {
            return false
        }
        newConnection.setCodeSigningRequirement(requirement.xpcRequirementString)
        newConnection.exportedInterface = NSXPCInterface(with: OchesCoreXPCProtocol.self)
        newConnection.exportedObject = CoreXPCExportedObject(
            dispatcher: dispatcher,
            peer: .verifiedDistributionXPC(
                teamID: requirement.expectedTeamID,
                signingIdentifier: requirement.expectedSigningIdentifier,
                effectiveUID: newConnection.effectiveUserIdentifier
            )
        )
        newConnection.resume()
        return true
    }
}

public final class CoreXPCClient: @unchecked Sendable {
    private let connection: NSXPCConnection

    public init(serviceName: String, expectedTeamID: String, expectedSigningIdentifier: String) throws {
        guard CoreXPCListenerDelegate.isValidSigningToken(serviceName),
              CoreXPCListenerDelegate.isValidSigningToken(expectedTeamID),
              CoreXPCListenerDelegate.isValidSigningToken(expectedSigningIdentifier) else {
            throw XPCIdentityError.emptyIdentityClaim
        }
        guard #available(macOS 13.0, *) else {
            throw XPCIdentityError.missingRequirementConfiguration
        }
        let req = PeerIdentityRequirement(
            expectedTeamID: expectedTeamID,
            expectedSigningIdentifier: expectedSigningIdentifier
        )
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NSXPCInterface(with: OchesCoreXPCProtocol.self)
        conn.setCodeSigningRequirement(req.xpcRequirementString)
        conn.resume()
        self.connection = conn
    }

    public init(endpoint: NSXPCListenerEndpoint, expectedTeamID: String, expectedSigningIdentifier: String) throws {
        guard CoreXPCListenerDelegate.isValidSigningToken(expectedTeamID),
              CoreXPCListenerDelegate.isValidSigningToken(expectedSigningIdentifier) else {
            throw XPCIdentityError.emptyIdentityClaim
        }
        guard #available(macOS 13.0, *) else {
            throw XPCIdentityError.missingRequirementConfiguration
        }
        let req = PeerIdentityRequirement(
            expectedTeamID: expectedTeamID,
            expectedSigningIdentifier: expectedSigningIdentifier
        )
        let conn = NSXPCConnection(listenerEndpoint: endpoint)
        conn.remoteObjectInterface = NSXPCInterface(with: OchesCoreXPCProtocol.self)
        conn.setCodeSigningRequirement(req.xpcRequirementString)
        conn.resume()
        self.connection = conn
    }

    public func dispatchJSON(
        _ requestData: Data,
        timeoutSeconds: TimeInterval = 5.0
    ) -> Result<Data, CoreRPCError> {
        let lock = NSLock()
        var finished = false
        var outcome: Result<Data, CoreRPCError> = .failure(.wire(SafeWireError(code: .unavailable, detail: "XPC_TIMEOUT")))
        let sem = DispatchSemaphore(value: 0)

        let complete: (Result<Data, CoreRPCError>) -> Void = { res in
            lock.lock()
            let shouldSignal = !finished
            if shouldSignal {
                finished = true
                outcome = res
            }
            lock.unlock()
            if shouldSignal { sem.signal() }
        }

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            complete(.failure(.wire(SafeWireError(code: .unavailable, detail: "XPC_CONNECTION_FAILED"))))
        }) as? OchesCoreXPCProtocol else {
            return .failure(.wire(SafeWireError(code: .unavailable, detail: "XPC_PROXY_UNAVAILABLE")))
        }

        proxy.dispatchJSON(requestData) { replyData in
            complete(.success(replyData))
        }

        _ = sem.wait(timeout: .now() + timeoutSeconds)
        lock.lock()
        let result = outcome
        lock.unlock()
        return result
    }

    public func invalidate() {
        connection.invalidate()
    }

    deinit {
        connection.invalidate()
    }
}
