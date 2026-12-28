import CryptoKit
import Foundation
import PeopleSDK

/// Replace this type with a connector for a provider you control.
struct DemoConnector: PeopleConnector {
  let network: String
  let ownerID = "demo-owner"
  let events: [InboxEvent]
  func receive() async throws -> [InboxEvent] { events }
}

@main
struct Demo {
  static func main() async throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      .deletingLastPathComponent().appendingPathComponent("people-engine")
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      print("Build the companion executable first with swift build, or run ./scripts/demo.sh.")
      throw PeopleAPI.Failure.unavailable
    }
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: directory) }
    let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    let inbox = try PeopleClient(
      executable: executable, source: .workspace(directory: directory, key: key))
    do { try await run(inbox) } catch {
      await inbox.close()
      throw error
    }
    await inbox.close()
  }

  static func run(_ inbox: PeopleClient) async throws {
    let team = DemoConnector(
      network: "Team",
      events: [
        .init(
          conversationID: "thread-1", displayName: "Sam", messageID: "1",
          timestamp: 1_760_000_000_000,
          mine: false, text: "Can we review the prototype today?"),
        .init(
          conversationID: "thread-1", displayName: "Sam", messageID: "2",
          timestamp: 1_760_000_090_000,
          mine: true, text: "Yes, I just pushed the update."),
      ])
    let chat = DemoConnector(
      network: "Chat",
      events: [
        .init(
          conversationID: "thread-1", displayName: "Sam", messageID: "1",
          timestamp: 1_760_000_045_000,
          mine: false, text: "I booked the small meeting room.")
      ])
    for source in [team, chat, team] { try await inbox.sync(from: source) }
    let initial = try await inbox.conversations()
    guard initial.count == 2, initial[0].person != initial[1].person else {
      throw PeopleAPI.Failure.unavailable
    }
    print("2 sources · 2 separate conversations · replay ignored")
    // Simulate a deliberate user link, never infer identity from display names.
    _ = try await inbox.request(
      .link(first: initial[0].chat, second: initial[1].chat, identity: false, chat: true))
    let rooms = try await inbox.conversations()
    guard rooms[0].chat == rooms[1].chat, rooms[0].person != rooms[1].person else {
      throw PeopleAPI.Failure.unavailable
    }
    var rows = [(String, PeopleAPI.Message)]()
    for room in rooms {
      let page = try await inbox.messages(in: room.route, limit: 20)
      rows += page.map { (room.network, $0) }
    }
    guard rows.count == 3 else { throw PeopleAPI.Failure.unavailable }
    print("1 linked chat · 2 original identities\n")
    for (network, message) in rows.sorted(by: { $0.1.cursor.at < $1.1.cursor.at }) {
      print("[\(network)] \(message.mine ? "You":"Sam")  \(message.text)")
    }
  }
}
