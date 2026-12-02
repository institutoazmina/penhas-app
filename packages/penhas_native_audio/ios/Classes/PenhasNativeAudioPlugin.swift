import Flutter
import UIKit

public class PenhasNativeAudioPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = PenhasNativeAudioPlugin()
        registrar.addMethodCallDelegate(instance, channel: FlutterMethodChannel(name: "penhas/evidence", binaryMessenger: registrar.messenger()))
        FlutterEventChannel(name: "penhas/evidence/events", binaryMessenger: registrar.messenger()).setStreamHandler(instance)
    }
    public static func handleBackground(_ identifier: String, completion: @escaping () -> Void) -> Bool {
        guard identifier == BackgroundUploader.identifier else { return false }
        NativeAudio.shared.handleBackground(completion: completion)
        return true
    }
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        NativeAudio.shared.listener = { events($0) }
        NativeAudio.shared.queue.async {
            do {
                let state = try NativeAudio.shared.currentState()
                DispatchQueue.main.async { events(state) }
            } catch {
                DispatchQueue.main.async { events(FlutterError(code: "native_audio", message: error.localizedDescription, details: nil)) }
            }
        }
        return nil
    }
    public func onCancel(withArguments arguments: Any?) -> FlutterError? { NativeAudio.shared.listener = nil; return nil }
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let audio = NativeAudio.shared
        let args = call.arguments as? [String: Any] ?? [:]
        func reply(_ value: Any?) { DispatchQueue.main.async { result(value) } }
        func failure(_ error: Error) { reply(FlutterError(code: "native_audio", message: error.localizedDescription, details: nil)) }
        audio.queue.async {
            do {
                switch call.method {
                case "configuredOwner":
                    let config = try Credentials.load()
                    reply(config != nil && config?.token.isEmpty == false &&
                          config?.token == args["token"] as? String &&
                          config?.endpoint == args["endpoint"] as? String
                          ? config?.owner : nil)
                case "configure":
                    guard let endpoint = args["endpoint"] as? String, let token = args["token"] as? String,
                          let owner = args["owner"] as? String else { throw StoreError.invalid }
                    let config = UploadCredentials(endpoint: endpoint, token: token, owner: owner)
                    try audio.configure(config); reply(nil)
                case "start":
                    guard let session = args["session"] as? String,
                          let config = try Credentials.load(),
                          config.owner == args["owner"] as? String,
                          config.endpoint == args["endpoint"] as? String,
                          config.token == args["token"] as? String else { throw StoreError.invalid }
                    try audio.start(session: session, chunkSeconds: args["chunkSeconds"] as? Int ?? 5,
                                    maxSeconds: args["maxSeconds"] as? Int ?? 900) { error in
                        if let error { failure(error) } else { reply(nil) }
                    }
                case "stop": try audio.stop(); reply(nil)
                case "pause": try audio.pause(); reply(nil)
                case "resume": try audio.resume(); reply(nil)
                case "list": reply(try audio.list())
                case "recoveryHistory":
                    guard let owner = args["owner"] as? String else { throw StoreError.invalid }
                    reply(try audio.recoveryHistory(owner: owner))
                case "retry": try audio.retry(); reply(nil)
                case "getState": reply(try audio.currentState())
                case "suspend": audio.suspend { error in if let error { failure(error) } else { reply(nil) } }
                default: reply(FlutterMethodNotImplemented)
                }
            } catch { failure(error) }
        }
    }
}
