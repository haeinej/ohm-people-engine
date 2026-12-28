import Foundation
import PeopleSDK

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? { nil }
}

/// Snapshot of recent plaintext messages. Uses full room state to exclude encrypted rooms.
public struct MatrixInbox: PeopleConnector {
  public let network = BridgeProvider.matrix.rawValue
  public let ownerID: String
  private let server: URL
  private let user: String
  private let token: String
  #if DEBUG
    var testResponse: (@Sendable (URLRequest) throws -> Data)?
  #endif

  public init(server: URL, user: String, accessToken: String) throws {
    guard let c = URLComponents(url: server, resolvingAgainstBaseURL: false),
      c.scheme == "https", let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
      c.query == nil, c.fragment == nil, c.path.isEmpty || c.path == "/",
      user.hasPrefix("@"), user.contains(":"), !accessToken.isEmpty,
      accessToken.utf8.count < 8192, accessToken.utf8.allSatisfy({ (33...126).contains($0) })
    else { throw BridgeError.malformed }
    let origin = URL(
      string: server.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    guard let origin else { throw BridgeError.malformed }
    self.server = origin
    self.user = user
    self.token = accessToken
    self.ownerID = origin.absoluteString + "|" + user
  }

  private func get(_ path: String, _ params: [URLQueryItem] = []) async throws -> Data {
    try await exchange(
      server.appending(path: "_matrix/client/v3/" + path).appending(queryItems: params))
  }

  private func exchange(_ url: URL, body: Data? = nil) async throws -> Data {
    var request = URLRequest(url: url, timeoutInterval: 45)
    if let body {
      request.httpMethod = "PUT"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    #if DEBUG
      if let testResponse { return try testResponse(request) }
    #endif
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.urlCredentialStorage = nil
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BridgeError.authorization }
    let limit = 16 * 1024 * 1024
    guard response.expectedContentLength <= limit else { throw BridgeError.tooLarge }
    var data = Data()
    for try await byte in bytes {
      guard data.count < limit else { throw BridgeError.tooLarge }
      data.append(byte)
    }
    return data
  }

  public func receive() async throws -> [InboxEvent] {
    let id = try await get("account/whoami")
    guard
      (try JSONSerialization.jsonObject(with: id) as? [String: Any])?["user_id"] as? String == user
    else { throw BridgeError.wrongAccount }
    let filter =
      #"{"presence":{"types":[]},"room":{"state":{"types":["m.room.name","m.room.encryption"]},"ephemeral":{"types":[]},"timeline":{"limit":50,"types":["m.room.message","m.room.redaction","m.room.encrypted","m.room.encryption","m.room.name"]}}}"#
    let data = try await get(
      "sync",
      [
        .init(name: "filter", value: filter),
        .init(name: "full_state", value: "true"), .init(name: "set_presence", value: "offline"),
      ])
    return try decode(data)
  }

  public func sendText(_ text: String, to room: String, transaction: UUID) async throws {
    guard room.hasPrefix("!"), !room.contains("/"), !text.isEmpty else {
      throw BridgeError.malformed
    }
    // Check the account and the current joined, non-encrypted room snapshot again just before sending.
    guard try await receive().contains(where: { $0.conversationID == room }) else {
      throw BridgeError.authorization
    }
    try Task.checkCancellation()
    let url = server.appending(path: "_matrix/client/v3/rooms").appending(component: room)
      .appending(path: "send/m.room.message").appending(component: transaction.uuidString)
    let data = try await exchange(
      url, body: JSONSerialization.data(withJSONObject: ["msgtype": "m.text", "body": text]))
    guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let id = response["event_id"] as? String, !id.isEmpty
    else { throw BridgeError.disconnected }
  }

  func decode(_ data: Data) throws -> [InboxEvent] {
    typealias Object = [String: Any]
    guard let root = try JSONSerialization.jsonObject(with: data) as? Object,
      let rooms = root["rooms"] as? Object, let joined = rooms["join"] as? [String: Object]
    else { throw BridgeError.malformed }
    var rows = [InboxEvent]()
    for (room, body) in joined {
      guard let state = (body["state"] as? Object)?["events"] as? [Object],
        let timeline = (body["timeline"] as? Object)?["events"] as? [Object]
      else { continue }
      let all = state + timeline
      if all.contains(where: {
        ["m.room.encryption", "m.room.encrypted"].contains($0["type"] as? String ?? "")
      }) {
        continue
      }
      if all.contains(where: { $0["type"] as? String == "m.room.redaction" }) {
        continue
      }
      var title = room
      for event in all where event["type"] as? String == "m.room.name" {
        if let name = (event["content"] as? Object)?["name"] as? String, !name.isEmpty {
          title = name
        }
      }
      for event in timeline where event["type"] as? String == "m.room.message" {
        guard let content = event["content"] as? Object,
          (event["unsigned"] as? Object)?["redacted_because"] == nil,
          (content["m.relates_to"] as? Object)?["rel_type"] as? String != "m.replace",
          let id = event["event_id"] as? String, let sender = event["sender"] as? String,
          let time = event["origin_server_ts"] as? Int64,
          let text = content["body"] as? String, !text.isEmpty
        else { continue }
        rows.append(
          .init(
            conversationID: room, displayName: title, messageID: id, timestamp: time,
            mine: sender == user, text: text, isGroup: true))
      }
    }
    return rows
  }
}
