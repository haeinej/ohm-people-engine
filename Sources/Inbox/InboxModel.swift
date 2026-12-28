import CryptoKit
import Foundation
import Observation
import PeopleSDK

/// The local example has no network code. Each action supplies one event.
struct LocalChannel: PeopleConnector {
  let network: String
  let ownerID = "sample"
  let event: InboxEvent
  func receive() async throws -> [InboxEvent] { [event] }
}

@Observable @MainActor
final class InboxModel {
  struct Row: Identifiable {
    let network: String
    let message: PeopleAPI.Message
    var id: String { message.route + message.cursor.id }
  }

  private(set) var rooms: [PeopleAPI.Conversation] = []
  private(set) var rows: [Row] = []
  var destination = "Team"
  var joined: Bool { rooms.count == 2 && rooms[0].chat == rooms[1].chat }
  var visible: [Row] { rows.filter { joined || $0.network == destination } }
  var busy = false
  var error: String?
  private var client: PeopleClient?
  private var directory: URL?
  private var clock: Int64 = 1_760_000_000_000

  func start() async throws {
    guard client == nil else { return }
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      .deletingLastPathComponent().appendingPathComponent("people-engine")
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    directory = folder
    let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    client = try PeopleClient(
      executable: executable, source: .workspace(directory: folder, key: key))
    try await append("Can we review the prototype?", to: "Team", mine: false)
    try await append("I booked a room for us.", to: "Chat", mine: false)
    try await append("I'll bring the latest build.", to: "Team", mine: true)
  }

  func close() async {
    await client?.close()
    client = nil
    if let directory { try? FileManager.default.removeItem(at: directory) }
    directory = nil
  }

  func append(_ text: String, to network: String, mine: Bool) async throws {
    guard let client, ["Team", "Chat"].contains(network), !text.isEmpty else {
      throw PeopleAPI.Failure.badRequest
    }
    clock += 1
    let event = InboxEvent(
      conversationID: "demo", displayName: "Sam", messageID: UUID().uuidString,
      timestamp: clock, mine: mine, text: text)
    try await client.sync(from: LocalChannel(network: network, event: event))
    try await refresh(client)
  }

  func toggleLink() async throws {
    guard let client, rooms.count == 2 else { throw PeopleAPI.Failure.unavailable }
    if joined {
      _ = try await client.request(.unlink(id: rooms[0].chat, identity: false))
    } else {
      _ = try await client.request(
        .link(first: rooms[0].chat, second: rooms[1].chat, identity: false, chat: true))
    }
    try await refresh(client)
  }

  private func refresh(_ client: PeopleClient) async throws {
    let rooms = try await client.conversations()
    var rows = [Row]()
    for room in rooms {
      let page = try await client.messages(in: room.route, limit: 50)
      rows += page.map { Row(network: room.network, message: $0) }
    }
    self.rooms = rooms
    self.rows = rows.sorted { ($0.message.cursor.at, $0.id) < ($1.message.cursor.at, $1.id) }
  }

  static func check() async throws {
    let model = InboxModel()
    do {
      try await model.start()
      guard model.visible.count == 2, !model.joined else { throw PeopleAPI.Failure.unavailable }
      try await model.toggleLink()
      guard model.visible.map(\.network) == ["Team", "Chat", "Team"] else {
        throw PeopleAPI.Failure.unavailable
      }
      try await model.append("See you there", to: "Chat", mine: true)
      try await model.toggleLink()
      model.destination = "Chat"
      guard model.visible.count == 2, model.visible.last?.message.text == "See you there",
        model.rooms[0].person != model.rooms[1].person
      else { throw PeopleAPI.Failure.unavailable }
    } catch {
      await model.close()
      throw error
    }
    await model.close()
    print("Inbox model: two connectors, link, local reply and split OK")
  }
}
