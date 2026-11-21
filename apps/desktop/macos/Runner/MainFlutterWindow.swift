import Cocoa
import FlutterMacOS

@objc protocol CoreReadinessProtocol {
  func readiness(withReply reply: @escaping (String) -> Void)
}

@objc protocol OchesCoreXPCProtocol {
  func readiness(withReply reply: @escaping (String) -> Void)
  func dispatchJSON(_ requestJSON: Data, withReply reply: @escaping (Data) -> Void)
}

class MainFlutterWindow: NSWindow {
  private var readinessChannel: FlutterMethodChannel?
  private var rpcChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let messenger = flutterViewController.engine.binaryMessenger

    let rChannel = FlutterMethodChannel(
      name: "com.oches.core/readiness",
      binaryMessenger: messenger
    )
    readinessChannel = rChannel
    rChannel.setMethodCallHandler { call, result in
      guard call.method == "readiness" else {
        result(FlutterMethodNotImplemented)
        return
      }
      Self.probeCore(result: result)
    }

    let xpcChannel = FlutterMethodChannel(
      name: "com.oches.core/rpc",
      binaryMessenger: messenger
    )
    rpcChannel = xpcChannel
    xpcChannel.setMethodCallHandler { call, result in
      guard call.method == "dispatch" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let requestJSON = call.arguments as? String,
            let requestData = requestJSON.data(using: .utf8) else {
        result(FlutterError(code: "INVALID_INPUT", message: "Expected JSON string payload", details: nil))
        return
      }
      Self.dispatchCoreRPC(requestData: requestData, result: result)
    }

    super.awakeFromNib()
  }

  private static func loadVerifiedXPCConfig() -> (service: String, team: String, identifier: String)? {
    func valid(_ value: String) -> Bool {
      !value.isEmpty && value.utf8.allSatisfy { byte in
        (48...57).contains(byte) || (65...90).contains(byte)
          || (97...122).contains(byte) || byte == 45 || byte == 46 || byte == 95
      }
    }
    guard #available(macOS 14.0, *),
      let service = Bundle.main.object(forInfoDictionaryKey: "OchesCoreServiceName") as? String,
      let team = Bundle.main.object(forInfoDictionaryKey: "OchesCoreTeamID") as? String,
      let identifier = Bundle.main.object(forInfoDictionaryKey: "OchesCoreSigningIdentifier") as? String,
      valid(service), valid(team), valid(identifier)
    else {
      return nil
    }
    return (service, team, identifier)
  }

  private static func probeCore(result: @escaping FlutterResult) {
    guard let cfg = loadVerifiedXPCConfig() else {
      result("unavailable")
      return
    }
    let connection = NSXPCConnection(serviceName: cfg.service)
    connection.remoteObjectInterface = NSXPCInterface(with: CoreReadinessProtocol.self)
    if #available(macOS 13.0, *) {
      connection.setCodeSigningRequirement(
        "anchor apple generic and certificate leaf[subject.OU] = \"\(cfg.team)\" and identifier \"\(cfg.identifier)\""
      )
    }
    var completed = false
    let finish = { (status: String) in
      DispatchQueue.main.async {
        guard !completed else { return }
        completed = true
        connection.invalidate()
        result(status)
      }
    }
    connection.interruptionHandler = { finish("unavailable") }
    connection.invalidationHandler = { finish("unavailable") }
    connection.resume()
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish("unavailable") }
    guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in finish("unavailable") }) as? CoreReadinessProtocol else {
      finish("unavailable")
      return
    }
    proxy.readiness { reply in
      // Readiness alone must never unlock mutating authority; main.dart maps readiness cleanly.
      finish(reply == "ready" ? "unavailable" : "unavailable")
    }
  }

  private static func dispatchCoreRPC(requestData: Data, result: @escaping FlutterResult) {
    guard let cfg = loadVerifiedXPCConfig() else {
      result(FlutterError(
        code: "UNAVAILABLE",
        message: "Core XPC service and distribution signing identity are not configured.",
        details: nil
      ))
      return
    }
    guard #available(macOS 13.0, *) else {
      result(FlutterError(code: "UNAVAILABLE", message: "macOS 13+ required for XPC signing checks.", details: nil))
      return
    }

    let connection = NSXPCConnection(serviceName: cfg.service)
    connection.remoteObjectInterface = NSXPCInterface(with: OchesCoreXPCProtocol.self)
    connection.setCodeSigningRequirement(
      "anchor apple generic and identifier \"\(cfg.identifier)\" and certificate leaf[subject.OU] = \"\(cfg.team)\""
    )

    let lock = NSLock()
    var completed = false
    let finish = { (payload: Any?) in
      lock.lock()
      let isFirst = !completed
      completed = true
      lock.unlock()
      guard isFirst else { return }
      DispatchQueue.main.async {
        connection.invalidate()
        result(payload)
      }
    }

    let failUnavailable: (String) -> Void = { reason in
      finish(FlutterError(code: "UNAVAILABLE", message: reason, details: nil))
    }

    connection.interruptionHandler = { failUnavailable("Core XPC connection interrupted.") }
    connection.invalidationHandler = { failUnavailable("Core XPC connection invalidated or peer failed signing requirement.") }
    connection.resume()

    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
      failUnavailable("Core XPC request timed out.")
    }

    guard let proxy = connection.remoteObjectProxyWithErrorHandler({ err in
      failUnavailable("Core XPC proxy error: \(err.localizedDescription)")
    }) as? OchesCoreXPCProtocol else {
      failUnavailable("Core XPC proxy does not conform to OchesCoreXPCProtocol.")
      return
    }

    proxy.dispatchJSON(requestData) { replyData in
      guard let jsonText = String(data: replyData, encoding: .utf8) else {
        failUnavailable("Core returned invalid UTF-8 response.")
        return
      }
      finish(jsonText)
    }
  }
}
