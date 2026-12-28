import Foundation
import PeopleSDK

public enum BridgeProvider: String, Sendable, CaseIterable {
  case telegram = "Telegram"
  case instagram = "Instagram"
  case linkedIn = "LinkedIn"
  case whatsApp = "WhatsApp"
  case kakaoTalk = "KakaoTalk"
  case iMessage = "iMessage"
  case matrix = "Matrix"
  case signal = "Signal"
  case line = "LINE"
  case googleMessages = "Google Messages"
  case messenger = "Messenger"
  case slack = "Slack"
  case bluesky = "Bluesky"
  case reddit = "Reddit"
  case x = "X"

  public var embeddedID: String? {
    switch self {
    case .signal: "signal"
    case .line: "line"
    case .googleMessages: "gmessages"
    case .messenger: "meta"
    case .slack: "slack"
    case .bluesky: "bluesky"
    case .reddit: "reddit"
    case .x: "twitter"
    default: nil
    }
  }
  public var isDevice: Bool { embeddedID != nil || self == .kakaoTalk || self == .whatsApp }
}

public enum BridgeError: Error, Equatable {
  case malformed, wrongAccount, unsupported, invalidProfile, disconnected, authorization, tooLarge
  case reconciliationRequired
}

/// Only normalized fields cross into the inbox. Raw replies can contain renewed credentials.
public struct BridgeBatch: PeopleConnector {
  public let provider: BridgeProvider
  public var network: String { provider.rawValue }
  public let ownerID: String
  let events: [InboxEvent]
  public func receive() async throws -> [InboxEvent] { events }

  struct Item: Decodable {
    let id: String
    let text: String
    let mine: Bool
    let at: Int64
  }
  private struct Page: Decodable {
    struct Thread: Decodable {
      struct History: Decodable { let items: [Item] }
      let id: String
      let title: String?
      let group: Bool?
      let messages: [Item]?
      let backfill: [Item]?
      let history: History?
    }
    let owner: String
    let complete: Bool
    let chats: [Thread]
    let session: Binding?
    struct Binding: Decodable {
      let owner: String?
      let ds_user_id: String?
    }
  }

  public static func page(_ provider: BridgeProvider, ownerID: String, data: Data) throws -> Self {
    guard [.telegram, .instagram, .linkedIn].contains(provider) else {
      throw BridgeError.unsupported
    }
    guard data.count <= 64 * 1024 * 1024 else { throw BridgeError.tooLarge }
    let page = try JSONDecoder().decode(Page.self, from: data)
    guard !ownerID.isEmpty, page.owner == ownerID else { throw BridgeError.wrongAccount }
    if let session = page.session {
      guard (provider == .instagram ? session.ds_user_id : session.owner) == ownerID else {
        throw BridgeError.wrongAccount
      }
    }
    guard page.complete else { throw BridgeError.malformed }
    var events = [InboxEvent]()
    for chat in page.chats {
      guard !chat.id.isEmpty else { throw BridgeError.malformed }
      var seen = Set<String>()
      for items in [chat.messages, chat.backfill, chat.history?.items] {
        for item in items ?? [] where seen.insert(item.id).inserted {
          guard !item.id.isEmpty, (0..<253_402_300_800_000).contains(item.at) else {
            throw BridgeError.malformed
          }
          events.append(
            .init(
              conversationID: chat.id,
              displayName: chat.title.flatMap { $0.isEmpty ? nil : $0 } ?? provider.rawValue,
              messageID: item.id, timestamp: item.at, mine: item.mine, text: item.text,
              isGroup: chat.group ?? true))
        }
      }
    }
    return Self(provider: provider, ownerID: ownerID, events: events)
  }
}

/// Use one decoder per authenticated process. Discard the decoder when the process exits.
public struct DeviceStream: Sendable {
  private struct Frame: Decodable {
    let kind: String
    let account: String?
    let chat: Chat?
    struct Chat: Decodable {
      let ID: String
      let Title: String?
      let Group: Bool?
      let Locked: Bool?
      let Timer: UInt32?
      let Clear: Bool?
      let Cleared: Int64?
      let Messages: [Message]?
    }
    struct Message: Decodable {
      let ID: String
      let Time: Int64
      let Mine: Bool
      let Body: String
      let Edited: Bool?
      let Delete: Bool?
    }
  }
  public let provider: BridgeProvider
  public let ownerID: String
  public private(set) var authenticated = false
  private var closed = false
  private var blocked = Set<String>()
  private var groups = Set<String>()

  public init(_ provider: BridgeProvider, ownerID: String) throws {
    guard provider.isDevice, !ownerID.isEmpty else { throw BridgeError.unsupported }
    self.provider = provider
    self.ownerID = ownerID
  }

  /// Pass every frame in order. Handle login challenges separately in your trusted host.
  public mutating func accept(_ data: Data) throws -> BridgeBatch? {
    guard !closed else { throw BridgeError.disconnected }
    do { return try decode(data) } catch {
      closed = true
      authenticated = false
      throw error
    }
  }

  private mutating func decode(_ data: Data) throws -> BridgeBatch? {
    guard data.count <= 16 * 1024 * 1024 else { throw BridgeError.tooLarge }
    let frame = try JSONDecoder().decode(Frame.self, from: data)
    if let id = frame.account, id != ownerID { throw BridgeError.wrongAccount }
    switch frame.kind {
    case "identity":
      guard frame.account == ownerID else { throw BridgeError.wrongAccount }
      authenticated = true
      return nil
    case "failed", "unlinked", "loginFailed", "xLoginFailed", "unsupported", "storage_error",
      "expired", "busy":
      throw BridgeError.disconnected
    case "chat": break
    default: return nil
    }
    guard authenticated else { throw BridgeError.wrongAccount }
    guard let chat = frame.chat, !chat.ID.isEmpty else { throw BridgeError.malformed }
    if chat.Locked == true || (chat.Timer ?? 0) > 0 { blocked.insert(chat.ID) }
    if blocked.contains(chat.ID) || chat.Clear == true || (chat.Cleared ?? 0) > 0 {
      throw BridgeError.reconciliationRequired
    }
    if chat.Group == true { groups.insert(chat.ID) }
    var events = [InboxEvent]()
    for message in chat.Messages ?? [] {
      if message.Delete == true || message.Edited == true {
        throw BridgeError.reconciliationRequired
      }
      guard !message.ID.isEmpty, (1..<253_402_300_800).contains(message.Time) else {
        throw BridgeError.malformed
      }
      events.append(
        .init(
          conversationID: chat.ID,
          displayName: chat.Title.flatMap { $0.isEmpty ? nil : $0 } ?? provider.rawValue,
          messageID: message.ID, timestamp: message.Time * 1000, mine: message.Mine,
          text: message.Body,
          isGroup: groups.contains(chat.ID) || chat.Group == nil))
    }
    return .init(provider: provider, ownerID: ownerID, events: events)
  }
}
