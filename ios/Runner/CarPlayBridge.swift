import Flutter
import Foundation

/// One entry in CarPlay's lists, as the Dart car library describes it.
struct CarNode {
  let id: String
  let title: String
  let subtitle: String?
  let art: URL?
  let browsable: Bool
  let playable: Bool
  let current: Bool
  /// In a long folder list, the letter group it opens under and its label.
  let group: Int?
  let groupLabel: String?
  /// The alphabet of a non-Latin group, whose letters can look Latin.
  let groupScript: String?

  init?(_ map: [String: Any]) {
    guard let id = map["id"] as? String, let title = map["title"] as? String else { return nil }
    self.id = id
    self.title = title
    subtitle = map["subtitle"] as? String
    art = (map["art"] as? String).flatMap(URL.init(string:))
    browsable = map["browsable"] as? Bool ?? false
    playable = map["playable"] as? Bool ?? false
    current = map["current"] as? Bool ?? false
    group = map["group"] as? Int
    groupLabel = map["groupLabel"] as? String
    groupScript = map["groupScript"] as? String
  }
}

/// The channel to the Dart car library (lib/car/carplay.dart).
final class CarPlayBridge: NSObject, FlutterStreamHandler {
  static let shared = CarPlayBridge()

  private var channel: FlutterMethodChannel?
  private var ready = false
  private var waiting: [() -> Void] = []
  private var connectionEvents: FlutterEventSink?
  var connected = false {
    didSet {
      if connected != oldValue { connectionEvents?(connected) }
    }
  }

  /// Called with the id of a list whose contents changed: "" for the tabs.
  var onChanged: ((String) -> Void)?

  /// Whether shuffle and repeat are offered, as the app's setting says.
  private(set) var modes = false
  var onModes: (() -> Void)?

  func attach(_ messenger: FlutterBinaryMessenger) {
    FlutterEventChannel(name: "org.minstrelplayer/carConnection", binaryMessenger: messenger)
      .setStreamHandler(self)
    let channel = FlutterMethodChannel(name: "org.minstrelplayer/carplay", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      switch call.method {
      case "ready":
        // Dart is listening now; send what CarPlay asked for meanwhile.
        self.ready = true
        let waiting = self.waiting
        self.waiting = []
        waiting.forEach { $0() }
        result(nil)
      case "changed":
        self.onChanged?(call.arguments as? String ?? "")
        result(nil)
      case "modes":
        self.modes = call.arguments as? Bool ?? false
        self.onModes?()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.channel = channel
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    connectionEvents = events
    // The car scene can precede Dart, including a launch without the phone screen.
    events(connected)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    connectionEvents = nil
    return nil
  }

  func call(_ method: String, _ arguments: Any? = nil, done: @escaping (Any?) -> Void) {
    let send = { [weak self] in
      guard let channel = self?.channel else { return done(nil) }
      channel.invokeMethod(method, arguments: arguments) { result in
        done(result is FlutterError || (result as AnyObject) === FlutterMethodNotImplemented ? nil : result)
      }
    }
    if ready { send() } else { waiting.append(send) }
  }

  func nodes(_ method: String, id: String? = nil, limit: Int? = nil, done: @escaping ([CarNode]) -> Void) {
    var args: [String: Any] = [:]
    if let id { args["id"] = id }
    if let limit { args["limit"] = limit }
    call(method, args) { result in
      done((result as? [[String: Any]] ?? []).compactMap(CarNode.init))
    }
  }
}
