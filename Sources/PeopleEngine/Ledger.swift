import Foundation

enum LinkMode: String, Codable, Sendable { case identity, chat, both }

struct Route: Codable, Sendable, Equatable {
  var network: String
  var original = UUID()
  var person: UUID
  var name: String
  var photo: String?
  var messages: [String: Item]
  var tint: Int? = nil
  var remote: RemoteDialog?
  var chat: UUID? = nil
  var chatID: UUID { chat ?? person }
}
struct Source: Codable, Sendable {
  var owner: String
  var mode: String
  var location: String?
  var paused = false
  var hidden = false
  var cursor: Int64 = 0
  var updated: Date?
  var reconciled: Date?
}
struct Change: Codable, Sendable {
  var when = Date()
  var action: String
  var count: Int
}
struct Ledger: Codable, Sendable {
  var outbox: [PendingSend]?
  var schema = 1
  var live: [String: Credentials]?
  var sources: [String: Source] = [:]
  var routes: [String: Route] = [:]
  var changes: [Change] = []
  var revision: Int64 = 0
  mutating func record(_ action: String, _ count: Int = 1) {
    revision += 1
    changes.append(Change(action: action, count: count))
    if changes.count > 1000 { changes.removeFirst(changes.count - 1000) }
  }
  // Legacy rows use their identity for both groups until the first explicit edit.
  func singleIdentity(in chat: UUID) -> UUID? {
    let ids = Set(routes.values.filter { $0.chatID == chat }.map(\.person))
    return ids.count == 1 ? ids.first : nil
  }
  func canLink(_ a: UUID, _ b: UUID, mode: LinkMode) -> Bool {
    guard a != b else { return false }
    let rows = routes.values.filter { $0.chatID == a || $0.chatID == b }
    guard rows.contains(where: { $0.chatID == a }), rows.contains(where: { $0.chatID == b }),
      rows.allSatisfy({ $0.remote?.room == nil && sources[$0.network]?.hidden == false })
    else { return false }
    if mode == .chat { return true }
    guard let left = singleIdentity(in: a), let right = singleIdentity(in: b) else { return false }
    return left != right || mode == .both
  }
  mutating func link(_ a: UUID, _ b: UUID, mode: LinkMode) throws {
    guard canLink(a, b, mode: mode) else { throw Problem.invalid }
    let left = singleIdentity(in: a)
    let right = singleIdentity(in: b)
    for key in routes.keys {
      guard var row = routes[key] else { continue }
      let prior = row.chatID
      if mode != .chat, let left, row.person == right {
        row.chat = prior
        row.person = left
      }
      if mode != .identity, prior == b { row.chat = a }
      routes[key] = row
    }
    record("link_" + mode.rawValue)
  }
  mutating func unlinkIdentity(_ id: UUID) {
    for key in routes.keys where routes[key]?.person == id {
      guard var row = routes[key] else { continue }
      row.chat = row.chatID
      row.person = row.original
      routes[key] = row
    }
    record("unlink_identity")
  }
  mutating func splitChats(_ id: UUID) {
    for key in routes.keys where routes[key]?.chatID == id {
      let original = routes[key]?.original
      routes[key]?.chat = original
    }
    record("unlink_chat")
  }
  func validate(previous: Ledger? = nil) throws {
    guard schema == 1, sources.keys.allSatisfy(validNetwork),
      Set(routes.values.map(\.original)).count == routes.count,
      sources.values.allSatisfy({ !$0.owner.isEmpty && $0.cursor >= 0 }),
      routes.allSatisfy({ key, r in
        key.count == 64 && sources[r.network] != nil
          && (previous?.routes[key]?.messages == r.messages
            || r.messages.allSatisfy { $0.key == $0.value.id })
      })
    else { throw Problem.corrupt }
  }
}
