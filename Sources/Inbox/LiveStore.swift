import CryptoKit
import Foundation
import PeopleBridges
import PeopleSDK

struct Incoming: PeopleConnector {
  let network: String
  let ownerID: String
  let events: [InboxEvent]
  func receive() async throws -> [InboxEvent] { events }
}

struct LiveRoom: Identifiable, Sendable {
  let id: String
  let route: String
  let title: String
  let at: Int64
  let group: Bool
}

actor LiveStore {
  private let client: PeopleClient
  private let directory: URL
  private let network: String
  private let owner: String
  private var latest = [String: LiveRoom]()
  private var recent = [[String]: SHA256.Digest]()
  private var hidden = Set<String>()

  init(network: String, owner: String) throws {
    self.network = network
    self.owner = owner
    directory = try Self.scratch()
    let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    let bin = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      .deletingLastPathComponent().appendingPathComponent("people-engine")
    client = try PeopleClient(executable: bin, source: .workspace(directory: directory, key: key))
  }

  static func scratch() throws -> URL {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return folder
  }

  func hide(_ id: String) {
    hidden.insert(id)
    latest[id] = nil
  }

  func ingest(_ events: [InboxEvent], snapshot: Bool = false) async throws -> [LiveRoom] {
    if snapshot {
      let retained = Set(events.map(\.conversationID))
      latest = latest.filter { retained.contains($0.key) }
    }
    for item in events.sorted(by: { $0.timestamp > $1.timestamp }) {
      try Task.checkCancellation()
      let id = item.conversationID
      if hidden.contains(id) { continue }
      let identity = [id, item.messageID]
      let fingerprint = SHA256.hash(data: Data(item.text.utf8))
      if let prior = recent[identity], latest[id] != nil {
        if prior != fingerprint || latest[id]?.group != item.isGroup { hide(id) }
        continue
      }
      if let prior = latest[id], prior.group != item.isGroup {
        hide(id)
        continue
      }
      do {
        try await client.sync(from: Incoming(network: network, ownerID: owner, events: [item]))
      } catch PeopleAPI.Failure.tooLarge {
        let fallback = InboxEvent(
          conversationID: id, displayName: item.displayName, messageID: item.messageID,
          timestamp: item.timestamp, mine: item.mine,
          text: "[Long message · open the original app]", isGroup: item.isGroup)
        try await client.sync(from: Incoming(network: network, ownerID: owner, events: [fallback]))
      } catch PeopleAPI.Failure.badRequest {
        // An edited item cannot safely replace an existing append-only record.
        hide(id)
        continue
      }
      if recent.count > 20000 { recent.removeAll(keepingCapacity: true) }
      recent[identity] = fingerprint
      if (latest[id]?.at ?? -1) <= item.timestamp {
        latest[id] = LiveRoom(
          id: id, route: try PeopleAPI.route(network: network, owner: owner, conversation: id),
          title: item.displayName, at: item.timestamp, group: item.isGroup)
      }
    }
    return latest.values.sorted { ($0.at, $0.id) > ($1.at, $1.id) }
  }

  func read(_ room: LiveRoom, before: PeopleAPI.Cursor?) async throws -> [PeopleAPI.Message] {
    guard latest[room.id]?.route == room.route else { throw BridgeError.wrongAccount }
    return try await client.messages(in: room.route, before: before, limit: 50)
  }

  func close() async {
    await client.close()
    try? FileManager.default.removeItem(at: directory)
  }
}
