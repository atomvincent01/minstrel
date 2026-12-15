import Flutter
import Foundation
import Security

/// One verified gap per handoff. Flutter calls and URLSession delegate
/// callbacks share the main queue. The system writes the bytes out of process.
final class BackgroundRangeDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  static let identifier = "org.minstrelplayer.backgroundDownloads"
  var backgroundCompletion: (() -> Void)? {
    didSet { if backgroundCompletion != nil { finishIfReady() } }
  }

  private struct Transfer {
    let task: URLSessionDownloadTask
    let url: URL
    let certificate: Data
    let file: URL
    let length: Int
    let result: FlutterResult
    var headers: [String: String]?
    var rejected = false
  }

  private var transfer: Transfer?
  private var pendingImport: String?
  private var eventsFinished = false
  private var pinnedCertificate: Data?
  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    config.timeoutIntervalForResource = 30 * 60
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    return URLSession(configuration: config, delegate: self, delegateQueue: .main)
  }()

  /// On a cold launch there is no Dart writer or pairing context for an
  /// earlier task. Cancel it and let the cache resume from its own journal.
  func reconnect() {
    session.getAllTasks { tasks in
      for task in tasks where task !== self.transfer?.task { task.cancel() }
    }
  }

  func fetch(_ arguments: Any?, _ result: @escaping FlutterResult) {
    guard transfer == nil, let args = arguments as? [String: Any],
      let raw = args["url"] as? String, let url = URL(string: raw),
      url.scheme == "https", url.host?.isEmpty == false,
      url.user == nil, url.password == nil, url.fragment == nil,
      let certificate = args["certificate"] as? FlutterStandardTypedData, !certificate.data.isEmpty,
      let headers = args["headers"] as? [String: String],
      let path = args["file"] as? String, path.hasPrefix("/"), path.hasSuffix(".range"),
      URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent == "music-cache",
      let length = args["length"] as? Int, length > 0,
      let cellular = args["cellular"] as? Bool
    else { result(nil); return }

    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    for (name, value) in headers {
      switch name.lowercased() {
      case "authorization", "range", "if-range", "accept-encoding", "want-repr-digest", "x-minstrel-base":
        request.setValue(value, forHTTPHeaderField: name)
      default:
        result(nil)
        return
      }
    }
    guard request.value(forHTTPHeaderField: "Range") != nil,
      request.value(forHTTPHeaderField: "If-Range") != nil,
      request.value(forHTTPHeaderField: "Authorization") != nil
    else { result(nil); return }
    request.allowsCellularAccess = cellular
    request.allowsExpensiveNetworkAccess = cellular
    let task = session.downloadTask(with: request)
    transfer = Transfer(task: task, url: url, certificate: certificate.data,
                        file: URL(fileURLWithPath: path), length: length, result: result)

    // A reused TLS connection doesn't necessarily issue another challenge.
    // Force a fresh socket on first use and whenever the paired leaf changes.
    if pinnedCertificate == certificate.data {
      task.resume()
    } else {
      pinnedCertificate = nil
      session.reset {
        if self.transfer?.task === task, self.transfer?.rejected == false { task.resume() }
      }
    }
  }

  func cancel(_ path: String?) {
    guard let current = transfer, current.file.path == path else { return }
    transfer?.rejected = true
    current.task.cancel()
  }

  /// Dart has already checked the pairing fingerprint. Only that exact
  /// Launchpad certificate may receive this request, even with a valid CA.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let space = challenge.protectionSpace
    guard let transfer, transfer.task === task, !transfer.rejected,
      space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      space.host.lowercased() == transfer.url.host?.lowercased(),
      space.port == (transfer.url.port ?? 443),
      let trust = space.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
      let leaf = chain.first, SecCertificateCopyData(leaf) as Data == transfer.certificate
    else { completionHandler(.cancelAuthenticationChallenge, nil); return }
    pinnedCertificate = transfer.certificate
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    guard let transfer, transfer.task === downloadTask,
      totalBytesWritten <= transfer.length,
      (downloadTask.response as? HTTPURLResponse)?.statusCode == 206
    else { downloadTask.cancel(); return }
  }

  // Background sessions follow redirects without consulting the redirect
  // delegate. Check the final URL and reject even a round trip to that URL.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    if transfer?.task === task && metrics.redirectCount > 0 { transfer?.rejected = true }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
  ) {
    guard let current = transfer, current.task === downloadTask, !current.rejected,
      pinnedCertificate == current.certificate,
      let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 206,
      response.url == current.url,
      let values = try? location.resourceValues(forKeys: [.fileSizeKey]), values.fileSize == current.length
    else { return }

    // URLSession removes its temporary file on return. Move only a complete
    // range, without overwriting an existing file or opening the partial.
    do {
      try FileManager.default.moveItem(at: location, to: current.file)
    } catch { return }
    var headers = [String: String]()
    for (name, value) in response.allHeaderFields {
      if let name = name as? String, let value = value as? String {
        headers[name.lowercased()] = value
      }
    }
    transfer?.headers = headers
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    guard let current = transfer, current.task === task else { return }
    transfer = nil
    if error != nil || current.rejected {
      if current.headers != nil { try? FileManager.default.removeItem(at: current.file) }
      current.result(nil)
    } else {
      if current.headers != nil { pendingImport = current.file.path }
      current.result(current.headers)
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    eventsFinished = true
    finishIfReady()
  }

  // Let Dart finish copying the accepted bytes before returning iOS's
  // completion handler. A cold launch never has an unclaimed import.
  func consumed(_ path: String?) {
    guard path == pendingImport else { return }
    pendingImport = nil
    finishIfReady()
  }

  private func finishIfReady() {
    guard eventsFinished, pendingImport == nil, let completion = backgroundCompletion else { return }
    eventsFinished = false
    backgroundCompletion = nil
    completion()
  }
}
