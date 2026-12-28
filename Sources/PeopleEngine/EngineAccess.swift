import Foundation
import PeopleSDK

/// Created only by the owner. A grant pins source routes and original identities,
/// so a later merge, account switch or re-import never widens access.
struct AgentPermissions {
  struct Grant: Sendable {
    let id: UUID
    let agent: String
    let scope: Scope
    let until: Date
    let interval: Range<Int64>
    let routes: [String: UUID]
  }
  typealias Scope = PeopleAPI.Scope
  private(set) var grants = [UUID: Grant]()

  mutating func allow(
    _ agent: String, scope: Scope, interval: Range<Int64>,
    until: Date, in state: Ledger, now: Date = .now
  ) throws -> Grant {
    guard !agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !interval.isEmpty, until > now
    else { throw PeopleAPI.Failure.denied }
    grants = grants.filter { $0.value.until > now }
    let matching = state.routes.filter { _, route in
      guard state.sources[route.network]?.hidden == false else { return false }
      switch scope {
      case .conversation(let chat): return chat == route.chatID
      case .person(let person): return person == route.person && route.remote?.room == nil
      }
    }
    guard !matching.isEmpty else { throw PeopleAPI.Failure.denied }
    let grant = Grant(
      id: UUID(), agent: agent, scope: scope, until: until, interval: interval,
      routes: matching.mapValues(\.original))
    grants[grant.id] = grant
    return grant
  }
  mutating func revoke(_ id: UUID) { grants[id] = nil }
  mutating func revokeAll() { grants.removeAll() }

  func read(
    _ query: PeopleAPI.Query, agent: String, token: UUID, in state: Ledger,
    now: Date = .now
  ) throws -> PeopleAPI.Result {
    guard let grant = grants[token], grant.agent == agent, now < grant.until,
      case .messages(let route, _, _, _) = query, let row = state.routes[route],
      grant.routes[route] == row.original
    else { throw PeopleAPI.Failure.denied }
    switch grant.scope {
    case .conversation(let id):
      guard row.chatID == id else { throw PeopleAPI.Failure.denied }
    case .person(let id):
      guard row.person == id, row.remote?.room == nil else { throw PeopleAPI.Failure.denied }
    }
    return try state.read(query, interval: grant.interval)
  }
}

extension Ledger {
  func read(_ query: PeopleAPI.Query, interval: Range<Int64>? = nil) throws -> PeopleAPI.Result {
    switch query {
    case .conversations:
      guard interval == nil else { throw PeopleAPI.Failure.denied }
      return .conversations(
        routes.keys.sorted().compactMap { key in
          guard let row = routes[key], sources[row.network]?.hidden == false else { return nil }
          return .init(
            route: key, network: row.network, name: row.name, person: row.person, chat: row.chatID)
        })
    case .messages(let key, let before, let limit, let search):
      guard (1...200).contains(limit), (search?.utf8.count ?? 0) <= 512 else {
        throw PeopleAPI.Failure.badRequest
      }
      guard let route = routes[key], sources[route.network]?.hidden == false else {
        throw PeopleAPI.Failure.denied
      }
      // Keep only the requested page in memory even when the history is large.
      var page = [Item]()
      for item in route.messages.values {
        if let interval, !interval.contains(item.at) { continue }
        if let before, (item.at, item.id) >= (before.at, before.id) { continue }
        if page.count == limit, let last = page.last, (item.at, item.id) <= (last.at, last.id) {
          continue
        }
        if let search, !search.isEmpty, !item.text.localizedCaseInsensitiveContains(search) {
          continue
        }
        let pos = page.firstIndex { ($0.at, $0.id) < (item.at, item.id) } ?? page.endIndex
        page.insert(item, at: pos)
        if page.count > limit { page.removeLast() }
      }
      return .messages(
        page.map {
          .init(
            cursor: .init(at: $0.at, id: $0.id), route: key, mine: $0.mine, text: $0.text,
            reply: interval == nil ? $0.reply : nil)
        })
    case .link, .unlink, .ingest, .allow, .revoke, .agentPage: throw PeopleAPI.Failure.denied
    }
  }
}
