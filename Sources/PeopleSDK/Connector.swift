import CryptoKit
import Foundation

/// Map provider IDs into stable strings. Keep OAuth tokens and cookies inside the adapter.
public struct InboxEvent: Sendable {
  public let conversationID: String
  public let displayName: String
  public let messageID: String
  public let timestamp: Int64
  public let mine: Bool
  public let text: String
  public let isGroup: Bool

  public init(
    conversationID: String, displayName: String, messageID: String,
    timestamp: Int64, mine: Bool, text: String, isGroup: Bool = false
  ) {
    self.conversationID = conversationID
    self.displayName = displayName
    self.messageID = messageID
    self.timestamp = timestamp
    self.mine = mine
    self.text = text
    self.isGroup = isGroup
  }
}

/// One source and one account per network namespace. Commit your provider
/// cursor only after sync(from:) succeeds. Replaying an unchanged event is safe.
public protocol PeopleConnector: Sendable {
  var network: String { get }
  var ownerID: String { get }
  func receive() async throws -> [InboxEvent]
}

extension PeopleClient {
  /// Returns the number of events accepted, including exact replays.
  @discardableResult
  public func sync(from connector: any PeopleConnector) async throws -> Int {
    let network = connector.network
    let owner = connector.ownerID
    let events = try await connector.receive()
    for event in events {
      try Task.checkCancellation()
      guard
        case .saved = try request(
          .ingest(
            network: network, owner: owner, conversation: event.conversationID,
            name: event.displayName,
            message: event.messageID, at: event.timestamp, mine: event.mine, text: event.text,
            group: event.isGroup
          ))
      else { throw PeopleAPI.Failure.unavailable }
    }
    return events.count
  }

  public func conversations() throws -> [PeopleAPI.Conversation] {
    guard case .conversations(let rows) = try request(.conversations) else {
      throw PeopleAPI.Failure.unavailable
    }
    return rows
  }

  public func messages(
    in route: String, before: PeopleAPI.Cursor? = nil, limit: Int = 50,
    search: String? = nil
  ) throws -> [PeopleAPI.Message] {
    guard
      case .messages(let rows) = try request(
        .messages(route: route, before: before, limit: limit, search: search))
    else { throw PeopleAPI.Failure.unavailable }
    return rows
  }
}

extension PeopleAPI {
  /// Opaque engine route. Never guess a delivery target from a name or a merged chat.
  public static func route(network: String, owner: String, conversation: String) throws -> String {
    func digest(_ parts: String...) throws -> String {
      try SHA256.hash(data: JSONEncoder().encode(parts)).map { String(format: "%02x", $0) }.joined()
    }
    return try digest(network, digest(network, owner), digest(conversation))
  }
}
