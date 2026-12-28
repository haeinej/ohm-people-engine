import CryptoKit
import Foundation
import PeopleSDK

@main struct Smoke {
  private static func checkPages(_ client: PeopleClient, room: PeopleAPI.Conversation) async throws
  {
    var cursor: PeopleAPI.Cursor?
    var seen = Set<String>()
    var count = 0
    // Page boundaries intentionally split groups of equal timestamps.
    while true {
      guard
        case .messages(let rows) = try await client.request(
          .messages(
            route: room.route, before: cursor, limit: 73
          )), rows.count <= 73
      else { throw PeopleAPI.Failure.unavailable }
      for row in rows {
        if let prior = cursor, (row.cursor.at, row.cursor.id) >= (prior.at, prior.id) {
          throw PeopleAPI.Failure.unavailable
        }
        let remaining = 513 - count
        guard row.cursor.at == Int64(100 + (remaining + 2) / 3),
          seen.insert(row.cursor.id).inserted
        else { throw PeopleAPI.Failure.unavailable }
        cursor = row.cursor
        count += 1
      }
      if rows.count < 73 { break }
    }
    guard count == 514,
      case .messages(let matches) = try await client.request(
        .messages(route: room.route, search: "NeEdLe")),
      matches.map(\.text) == ["needle 502", "needle 251", "needle 0"],
      case .messages(let continuation) = try await client.request(
        .messages(
          route: room.route, before: matches[0].cursor, limit: 1, search: "needle"
        )), continuation.map(\.text) == ["needle 251"]
    else {
      throw PeopleAPI.Failure.unavailable
    }
    let scoped = try await client.allow(
      agent: "reader", scope: .conversation(room.chat),
      timestamps: 100..<110, until: .now.addingTimeInterval(60))
    let allowed = try await scoped.messages(route: room.route)
    let search = try await scoped.messages(route: room.route, search: "needle")
    guard allowed.count == 28, allowed.first?.cursor.at == 109,
      allowed.last?.text == "from adapter", search.map(\.text) == ["needle 0"],
      let end = allowed.last?.cursor
    else { throw PeopleAPI.Failure.unavailable }
    let after = try await scoped.messages(route: room.route, before: end)
    guard after.isEmpty else { throw PeopleAPI.Failure.unavailable }
    try await client.revoke(scoped)
  }

  static func main() async throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[1])
    try await testBridges(executable)
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }
    let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    let client = try PeopleClient(
      executable: executable, source: .workspace(directory: folder, key: secret, seedFixture: true))
    guard case .conversations(let chats) = try await client.request(.conversations),
      chats.count == 2, chats[0].person != chats[1].person, chats[0].name == chats[1].name,
      case .messages(let page) = try await client.request(
        .messages(route: chats[0].route, limit: 2)),
      page.count == 2, page[0].cursor.id == "4", page[1].cursor.id == "3",
      case .messages(let older) = try await client.request(
        .messages(route: chats[0].route, before: page[1].cursor, search: "Fixture")),
      older.map(\.cursor.id) == ["2", "1"]
    else { throw PeopleAPI.Failure.badRequest }
    do {
      _ = try await client.request(.messages(route: chats[0].route, limit: 0))
      throw PeopleAPI.Failure.unavailable
    } catch PeopleAPI.Failure.badRequest {}
    guard
      case .saved = try await client.request(
        .link(first: chats[0].chat, second: chats[1].chat, identity: true, chat: false))
    else { throw PeopleAPI.Failure.unavailable }
    await client.close()
    let again = try PeopleClient(
      executable: executable, source: .workspace(directory: folder, key: secret))
    guard case .conversations(let merged) = try await again.request(.conversations),
      merged.count == 2,
      merged[0].person == merged[1].person, merged[0].chat != merged[1].chat
    else {
      throw PeopleAPI.Failure.unavailable
    }
    let event = PeopleAPI.Query.ingest(
      network: "iMessage", owner: "demo", conversation: "1", name: "Taylor",
      message: "1", at: 100, mine: false, text: "from adapter")
    guard case .saved(let revision) = try await again.request(event),
      case .saved(let replayed) = try await again.request(event), revision == replayed,
      case .conversations(let updated) = try await again.request(.conversations),
      let new = updated.first(where: { $0.network == "iMessage" }), updated.count == 3,
      case .messages(let rows) = try await again.request(.messages(route: new.route)),
      rows.count == 1, rows[0].text == "from adapter"
    else { throw PeopleAPI.Failure.unavailable }
    let reader = try await again.allow(
      agent: "demo", scope: .conversation(new.chat),
      timestamps: 100..<101, until: .now.addingTimeInterval(60))
    let allowed = try await reader.messages(route: new.route)
    guard reader.routes == [new.route], allowed.count == 1 else {
      throw PeopleAPI.Failure.unavailable
    }
    do {
      _ = try await reader.messages(route: merged[0].route)
      throw PeopleAPI.Failure.unavailable
    } catch PeopleAPI.Failure.denied {}
    try await again.revoke(reader)
    do {
      _ = try await reader.messages(route: new.route)
      throw PeopleAPI.Failure.unavailable
    } catch PeopleAPI.Failure.denied {}
    print("Scoped SDK reader, cross-route denial and immediate revocation OK")
    // Backfill older events after the newest event is already on disk.
    for n in (0..<513).reversed() {
      let text = n.isMultiple(of: 251) ? "needle \(n)" : "page \(n)"
      let append = PeopleAPI.Query.ingest(
        network: "iMessage", owner: "demo", conversation: "1", name: "Taylor",
        message: "backfill-\(n)", at: Int64(101 + n / 3), mine: false, text: text)
      guard case .saved = try await again.request(append) else {
        throw PeopleAPI.Failure.unavailable
      }
    }
    guard
      case .saved(let linkRevision) = try await again.request(
        .link(
          first: new.chat, second: merged[0].chat, identity: false, chat: true
        ))
    else { throw PeopleAPI.Failure.unavailable }
    await again.close()
    let reopened = try PeopleClient(
      executable: executable, source: .workspace(directory: folder, key: secret))
    guard case .saved(let replay) = try await reopened.request(event), replay == linkRevision,
      case .messages(let other) = try await reopened.request(.messages(route: merged[0].route)),
      other.count == 4
    else { throw PeopleAPI.Failure.unavailable }
    try await checkPages(reopened, room: new)
    let joined = try await reopened.allow(
      agent: "reader", scope: .conversation(new.chat),
      timestamps: 0..<300, until: .now.addingTimeInterval(60))
    guard joined.routes.contains(merged[0].route),
      case .saved = try await reopened.request(.unlink(id: new.chat, identity: false)),
      case .saved = try await reopened.request(.unlink(id: merged[0].person, identity: true))
    else { throw PeopleAPI.Failure.unavailable }
    do {
      _ = try await joined.messages(route: merged[0].route)
      throw PeopleAPI.Failure.unavailable
    } catch PeopleAPI.Failure.denied {}
    await reopened.close()
    let split = try PeopleClient(
      executable: executable, source: .workspace(directory: folder, key: secret))
    guard case .conversations(let routes) = try await split.request(.conversations),
      Set(routes.map(\.chat)).count == 3, Set(routes.map(\.person)).count == 3,
      case .messages(let restored) = try await split.request(.messages(route: merged[0].route)),
      restored.count == 4
    else { throw PeopleAPI.Failure.unavailable }
    try await checkPages(split, room: new)
    await split.close()
    print(
      "514 paged rows, same-time cursors, cross-page search, scoped windows and metadata-only commits OK"
    )
    let readonly = try PeopleClient(executable: executable, source: .fixture)
    do {
      _ = try await readonly.request(event)
      throw PeopleAPI.Failure.unavailable
    } catch PeopleAPI.Failure.denied {}
    await readonly.close()
    print(
      "Swift SDK → private service → SQLite restart, scoped pagination, search and independent links OK"
    )
  }
}
