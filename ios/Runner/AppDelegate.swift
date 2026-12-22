import AVFoundation
import AVKit
import BackgroundTasks
import Darwin
import Flutter
import MediaPlayer
import Network
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  /// One engine for the phone screen and CarPlay. CarPlay may start the app
  /// with no phone screen at all, so the engine can't belong to either.
  lazy var engine = FlutterEngine(name: "minstrel")
  private let rendererRefresh = RendererRefresh()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    engine.run()
    GeneratedPluginRegistrant.register(with: engine)
    engine.registrar(forPlugin: "AirPlayPicker")?.register(
      AirPlayPickerFactory(), withId: "org.minstrelplayer/airPlay")
    CarPlayBridge.shared.attach(engine.binaryMessenger)
    rendererRefresh.attach(engine.binaryMessenger)
    SystemVolume.shared.attach(engine.binaryMessenger)
    FlutterEventChannel(name: "org.minstrelplayer/preloadNetwork", binaryMessenger: engine.binaryMessenger)
      .setStreamHandler(PreloadNetwork())
    DeviceStorage.shared.attach(engine.binaryMessenger)
    FlutterMethodChannel(name: "org.minstrelplayer/lan", binaryMessenger: engine.binaryMessenger)
      .setMethodCallHandler { call, result in
        guard call.method == "prefixes" else { result(FlutterMethodNotImplemented); return }
        result(Self.lanPrefixes())
      }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// IPv4 addresses and prefix lengths on active Wi-Fi and Ethernet interfaces.
  private static func lanPrefixes() -> [String: Int] {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0, let head = interfaces else { return [:] }
    defer { freeifaddrs(head) }

    var prefixes: [String: Int] = [:]
    let active = UInt32(IFF_UP | IFF_RUNNING)
    var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
      let interface = entry.pointee
      guard interface.ifa_flags & active == active,
        interface.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
        String(cString: interface.ifa_name).hasPrefix("en"),
        let address = interface.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
        let mask = interface.ifa_netmask
      else { continue }

      let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
      }
      let prefix = bits.nonzeroBitCount
      guard (~bits).leadingZeroBitCount == prefix else { continue }
      guard getnameinfo(
        address, socklen_t(address.pointee.sa_len), &host, socklen_t(INET_ADDRSTRLEN),
        nil, 0, NI_NUMERICHOST
      ) == 0 else { continue }
      prefixes[String(cString: host)] = prefix
    }
    return prefixes
  }
}

/// Give an existing network player session a chance to refresh Now Playing.
/// A cold launch has no confirmed session and must never start playback.
private final class RendererRefresh: NSObject {
  private let identifier = "org.minstrelplayer.minstrel.rendererRefresh"
  private var running: BGTask?
  private var active = false
  private var channel: FlutterMethodChannel?

  private var allowed: Bool {
    active && UIApplication.shared.backgroundRefreshStatus == .available
  }

  func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "org.minstrelplayer/rendererRefresh", binaryMessenger: messenger)
    self.channel = channel
    NotificationCenter.default.addObserver(self, selector: #selector(update(_:)),
      name: UIApplication.backgroundRefreshStatusDidChangeNotification, object: nil)
    let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) {
      [weak self] task in
      guard let self, self.allowed, self.running == nil else {
        task.setTaskCompleted(success: true)
        return
      }
      self.running = task
      self.update()
      task.expirationHandler = { [weak self, weak task] in
        DispatchQueue.main.async {
          guard let self, let task, self.running === task else { return }
          self.finish(task, success: false, cancel: true)
        }
      }
      channel.invokeMethod("refresh", arguments: nil) { [weak self, weak task] reply in
        guard let task else { return }
        self?.finish(task, success: reply as? Bool == true)
      }
    }
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, call.method == "setActive", let active = call.arguments as? Bool else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.active = registered && active
      self.update()
      result(nil)
    }
  }

  @objc private func update(_ notification: Notification? = nil) {
    guard allowed else {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
      if let task = running { finish(task, success: true, cancel: true) }
      return
    }
    // iOS chooses the time. Re-submitting the same identifier replaces a pending request.
    do {
      try BGTaskScheduler.shared.submit(BGAppRefreshTaskRequest(identifier: identifier))
    } catch {
      NSLog("Could not schedule renderer refresh: %@", error.localizedDescription)
    }
  }

  private func finish(_ task: BGTask, success: Bool, cancel: Bool = false) {
    guard running === task else { return }
    running = nil
    task.expirationHandler = nil
    if cancel { channel?.invokeMethod("expire", arguments: nil) }
    task.setTaskCompleted(success: success)
  }
}

/// Only the phone or tablet's output sheet creates this view.
private final class AirPlayPickerFactory: NSObject, FlutterPlatformViewFactory {
  func create(
    withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?
  ) -> FlutterPlatformView {
    AirPlayPicker(frame: frame)
  }
}

private final class AirPlayPicker: NSObject, FlutterPlatformView {
  private let picker: AVRoutePickerView

  init(frame: CGRect) {
    picker = AVRoutePickerView(frame: frame)
    super.init()
    picker.accessibilityLabel = "Choose audio route"
  }

  func view() -> UIView { picker }
}

/// Monitor only while preloading is enabled. Personal hotspots need the
/// same opt-in as cellular data, even when reached over Wi-Fi.
final class PreloadNetwork: NSObject, FlutterStreamHandler {
  private var monitor: NWPathMonitor?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    monitor?.cancel()
    let current = NWPathMonitor()
    monitor = current
    current.pathUpdateHandler = { [weak self, weak current] path in
      guard let current = current, self?.monitor === current else { return }
      if path.status != .satisfied {
        events("offline")
      } else if path.usesInterfaceType(.cellular) {
        events("cellular")
      } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
        events(path.isExpensive ? "cellular" : "wifi")
      } else {
        events("offline")
      }
    }
    current.start(queue: .main)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    monitor?.cancel()
    monitor = nil
    return nil
  }
}

/// Room on the volume the offline cache lives on, and keeping the cache out
/// of the user's backups (lib/cache/device_storage.dart).
final class DeviceStorage {
  static let shared = DeviceStorage()

  func attach(_ messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "org.minstrelplayer/storage", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "space":
          result(Self.space())
        case "saveCopy":
          guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String
          else {
            result(FlutterError(code: "arguments", message: "path is required", details: nil))
            return
          }
          Self.export(URL(fileURLWithPath: path), result)
        case "excludeFromBackup":
          // Several gigabytes of cached music would otherwise go into iCloud
          // backup, where it would be pointless: it is a copy of a library
          // that lives at home and is re-fetched from there.
          guard let path = call.arguments as? String else { result(nil); return }
          var url = URL(fileURLWithPath: path)
          var values = URLResourceValues()
          values.isExcludedFromBackup = true
          try? url.setResourceValues(values)
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  /// Hands a file the app has already fetched to the document picker, which
  /// is where somebody chooses what becomes of it — On My iPhone, iCloud
  /// Drive, or anywhere else they have.
  ///
  /// iOS has no Downloads folder to write to, and this is its equivalent:
  /// the system does the copying, so a film never passes through memory or
  /// holds up the app.
  private static func export(_ file: URL, _ result: @escaping FlutterResult) {
    guard
      let root = UIApplication.shared.connectedScenes
        .compactMap({ ($0 as? UIWindowScene)?.windows.first { $0.isKeyWindow } })
        .first?.rootViewController
    else {
      result(["status": "unsupported"])
      return
    }
    let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
    let delegate = ExportDelegate(result)
    picker.delegate = delegate
    // The picker holds only a weak delegate, so it is kept alive here until
    // it has answered.
    exporting = delegate
    root.present(picker, animated: true)
  }

  private static var exporting: ExportDelegate?

  /// What iOS says an app may still write.
  ///
  /// The "important usage" figure is the one Settings shows and the one a
  /// download should trust: it counts room the system would reclaim by
  /// purging other apps' caches. It is optional, though, and simulators
  /// report none of these, so it falls back to the plain free space and
  /// then to the file system's own figures.
  private static func space() -> [String: NSNumber]? {
    // The app's own home directory: always there, and on the same volume as
    // Application Support, where the cache lives. Asking about Application
    // Support itself fails on a fresh install, before anything creates it.
    let url = URL(fileURLWithPath: NSHomeDirectory())
    let values = try? url.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
      .volumeTotalCapacityKey,
    ])
    var free = values?.volumeAvailableCapacityForImportantUsage
    if free == nil, let plain = values?.volumeAvailableCapacity { free = Int64(plain) }
    var total = values?.volumeTotalCapacity.map { Int64($0) }
    if free == nil || total == nil {
      let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
      free = free ?? (attrs?[.systemFreeSize] as? NSNumber)?.int64Value
      total = total ?? (attrs?[.systemSize] as? NSNumber)?.int64Value
    }
    guard let free, let total, total > 0 else { return nil }
    return ["free": NSNumber(value: free), "total": NSNumber(value: total)]
  }
}

/// Answers the save once the document picker is done with it.
private final class ExportDelegate: NSObject, UIDocumentPickerDelegate {
  private var result: FlutterResult?

  init(_ result: @escaping FlutterResult) {
    self.result = result
  }

  /// Called once, whichever way it ends; the picker is dismissed by itself.
  private func answer(_ value: [String: Any]) {
    result?(value)
    result = nil
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
  ) {
    answer(["status": "saved", "where": urls.first?.lastPathComponent ?? ""])
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    answer(["status": "cancelled"])
  }
}

/// The phone's media volume, 0 to 1, for the slider on Now Playing
/// (lib/playback/system_volume.dart). iOS lets apps change it only through
/// the system's own volume control, MPVolumeView, so its slider is kept off
/// screen and set from Dart.
final class SystemVolume: NSObject, FlutterStreamHandler {
  static let shared = SystemVolume()

  private lazy var view: MPVolumeView = {
    let v = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 100, height: 40))
    v.isHidden = false
    v.alpha = 0.01
    return v
  }()
  private var events: FlutterEventSink?
  private var observation: NSKeyValueObservation?

  func attach(_ messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "org.minstrelplayer/volume", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard let self else { return }
        switch call.method {
        case "get":
          result(Double(AVAudioSession.sharedInstance().outputVolume))
        case "set":
          let value = (call.arguments as? NSNumber)?.floatValue ?? 0
          self.slider()?.setValue(value, animated: false)
          self.slider()?.sendActions(for: .valueChanged)
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    FlutterEventChannel(name: "org.minstrelplayer/volume/changes", binaryMessenger: messenger)
      .setStreamHandler(self)
  }

  /// The view must be in a window for its slider to take effect.
  private func slider() -> UISlider? {
    if view.window == nil {
      let window = UIApplication.shared.connectedScenes
        .compactMap { ($0 as? UIWindowScene)?.windows.first { $0.isKeyWindow } }
        .first
      window?.addSubview(view)
    }
    return view.subviews.compactMap { $0 as? UISlider }.first
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.events = events
    // Changes with the side buttons, or from Control Center.
    observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
      guard let v = change.newValue else { return }
      DispatchQueue.main.async { self?.events?(Double(v)) }
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    observation = nil
    events = nil
    return nil
  }
}
