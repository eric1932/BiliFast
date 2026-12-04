import Foundation
import Network

/// Serves the app's Media folder on the loopback interface with byte ranges and keep-alive, as BiliFast's BTR engine
/// serves its local HLS to AVPlayer.
final class MediaServer: @unchecked Sendable {
  private let root: URL
  private let queue = DispatchQueue(label: "rateprobe.server")
  private var listener: NWListener?
  private var files: [String: Data] = [:]
  private var reported = false

  init(root: URL) {
    self.root = root.standardizedFileURL
  }

  /// Calls `ready` once, on the server's queue, with the port or nil.
  func start(ready: @escaping @Sendable (UInt16?) -> Void) {
    let report: @Sendable (UInt16?) -> Void = { [weak self] port in
      guard let self, !self.reported else { return }
      self.reported = true
      ready(port)
    }
    do {
      let parameters = NWParameters.tcp
      parameters.requiredInterfaceType = .loopback
      let listener = try NWListener(using: parameters)
      listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
      listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready: report(listener?.port?.rawValue)
        case .failed, .cancelled: report(nil)
        default: break
        }
      }
      self.listener = listener
      listener.start(queue: queue)
    } catch {
      report(nil)
    }
  }

  private func serve(_ connection: NWConnection) {
    connection.start(queue: queue)
    read(connection, Data())
  }

  /// Answers a request already whole in `pending` (a pipelined one) before reading more.
  private func read(_ connection: NWConnection, _ pending: Data) {
    if let end = pending.range(of: Data([13, 10, 13, 10])) {
      let head = String(decoding: pending[pending.startIndex..<end.lowerBound], as: UTF8.self)
      let rest = Data(pending[end.upperBound...])
      answer(head, on: connection) { [weak self] keepAlive in
        if keepAlive { self?.read(connection, rest) } else { connection.cancel() }
      }
      return
    }
    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
      guard let self else { return }
      var buffer = pending
      if let data { buffer.append(data) }
      if buffer.range(of: Data([13, 10, 13, 10])) == nil, complete || error != nil {
        connection.cancel()
      } else {
        self.read(connection, buffer)
      }
    }
  }

  private func answer(_ head: String, on connection: NWConnection, then next: @escaping (Bool) -> Void) {
    let lines = head.components(separatedBy: "\r\n")
    let request = lines.first?.split(separator: " ").map(String.init) ?? []
    guard request.count >= 2 else {
      connection.cancel()
      return
    }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let keepAlive = headers["connection"]?.lowercased() != "close"
    let headOnly = request[0] == "HEAD"
    let path = (request[1].split(separator: "?").first.map(String.init) ?? "").removingPercentEncoding ?? ""
    guard let data = file(path) else {
      send(connection, status: "404 Not Found", headers: [:], body: Data(), headOnly: headOnly, keepAlive: keepAlive,
           then: next)
      return
    }
    var fields = ["Content-Type": Self.type(of: path), "Accept-Ranges": "bytes"]
    var status = "200 OK"
    var range = 0..<data.count
    if let spec = headers["range"] {
      guard let parsed = Self.range(spec, total: data.count) else {
        send(connection, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(data.count)"],
             body: Data(), headOnly: headOnly, keepAlive: keepAlive, then: next)
        return
      }
      range = parsed
      status = "206 Partial Content"
      fields["Content-Range"] = "bytes \(parsed.lowerBound)-\(parsed.upperBound - 1)/\(data.count)"
    }
    send(connection, status: status, headers: fields, body: data.subdata(in: range), headOnly: headOnly,
         keepAlive: keepAlive, then: next)
  }

  private func send(_ connection: NWConnection, status: String, headers: [String: String], body: Data, headOnly: Bool,
                    keepAlive: Bool, then next: @escaping (Bool) -> Void) {
    var text = "HTTP/1.1 \(status)\r\n"
    for (key, value) in headers { text += "\(key): \(value)\r\n" }
    text += "Content-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
    var out = Data(text.utf8)
    if !headOnly { out.append(body) }
    connection.send(content: out, completion: .contentProcessed { error in
      next(keepAlive && error == nil)
    })
  }

  private func file(_ path: String) -> Data? {
    if let cached = files[path] { return cached }
    let url = root.appendingPathComponent(String(path.drop { $0 == "/" })).standardizedFileURL
    guard url.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: url, options: .alwaysMapped) else {
      return nil
    }
    files[path] = data
    return data
  }

  static func type(of path: String) -> String {
    if path.hasSuffix(".m3u8") { return "application/vnd.apple.mpegurl" }
    if path.hasSuffix("audio.m4s") { return "audio/mp4" }
    if path.hasSuffix(".m4s") || path.hasSuffix(".mp4") { return "video/mp4" }
    return "application/octet-stream"
  }

  /// One range of `bytes=a-b`, `bytes=a-` or `bytes=-n`.
  static func range(_ spec: String, total: Int) -> Range<Int>? {
    guard spec.hasPrefix("bytes="), total > 0 else { return nil }
    let first = spec.dropFirst(6).split(separator: ",").first ?? ""
    let parts = first.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return nil }
    let start = Int(parts[0].trimmingCharacters(in: .whitespaces))
    let end = Int(parts[1].trimmingCharacters(in: .whitespaces))
    switch (start, end) {
    case let (start?, end?):
      guard start <= end, start < total else { return nil }
      return start..<min(end + 1, total)
    case let (start?, nil):
      guard start < total else { return nil }
      return start..<total
    case let (nil, suffix?):
      guard suffix > 0 else { return nil }
      return max(0, total - suffix)..<total
    default:
      return nil
    }
  }
}
