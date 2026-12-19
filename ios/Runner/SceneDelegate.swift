import Flutter
import UIKit
import UniformTypeIdentifiers

/// The phone screen, showing the app's shared engine.
class SceneDelegate: FlutterSceneDelegate {
  // UIKit hands the file off asynchronously. Keep the last controller
  // alive until the next handoff or until this screen disconnects.
  private var videoMenu: UIDocumentInteractionController?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    if let windowScene = scene as? UIWindowScene,
      let app = UIApplication.shared.delegate as? AppDelegate
    {
      let window = UIWindow(windowScene: windowScene)
      window.rootViewController = FlutterViewController(
        engine: app.engine, nibName: nil, bundle: nil)
      self.window = window
      window.makeKeyAndVisible()
    }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  /// Offer the downloaded file to installed players on the phone or iPad.
  func openVideo(_ file: URL, mimeType: String?) -> Bool {
    guard let window, window.isKeyWindow,
      let root = window.rootViewController, root.presentedViewController == nil,
      let view = root.viewIfLoaded, view.window === window,
      FileManager.default.isReadableFile(atPath: file.path)
    else { return false }

    let menu = UIDocumentInteractionController(url: file)
    // Let iOS infer the type from the filename if the server gave no useful MIME type.
    if let mimeType, let type = UTType(mimeType: mimeType), type.conforms(to: .movie), !type.isDynamic {
      menu.uti = type.identifier
    }
    let anchor = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
    guard menu.presentOpenInMenu(from: anchor, in: view, animated: true) else { return false }
    videoMenu = menu
    return true
  }

  override func sceneDidDisconnect(_ scene: UIScene) {
    // The engine outlives this screen; free it for the next one.
    videoMenu = nil
    (window?.rootViewController as? FlutterViewController)?.engine.viewController = nil
    window = nil
    super.sceneDidDisconnect(scene)
  }
}
