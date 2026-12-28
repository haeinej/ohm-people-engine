import Foundation

extension Ledger {
  mutating func ingest(_ network: String, _ batch: Batch, mode: String, location: String? = nil)
    throws
  {
    guard validNetwork(network), !batch.owner.isEmpty, batch.cursor >= 0,
      Set(batch.chats.map(\.id)).count == batch.chats.count
    else { throw Problem.invalid }
    var state = sources[network] ?? Source(owner: batch.owner, mode: mode, location: location)
    guard state.owner == batch.owner else { throw Problem.wrongOwner }
    guard !state.paused, state.mode == mode, batch.complete || batch.cursor >= state.cursor else {
      throw Problem.invalid
    }
    var keys = Set<String>()
    var added = 0
    var edited = 0
    var removed = 0
    for c in batch.chats {
      guard !c.id.isEmpty, c.name.utf8.count < 4096, (c.photo?.utf8.count ?? 0) < 1_000_000 else {
        throw Problem.invalid
      }
      let k = digest(network, batch.owner, c.id)
      keys.insert(k)
      let id = UUID()
      var row =
        routes[k] ?? Route(network: network, original: id, person: id, name: c.name, messages: [:])
      row.name = c.name
      if batch.complete || c.photo != nil { row.photo = c.photo }
      var seen = Set<String>()
      for item in c.messages {
        guard !item.id.isEmpty, item.at >= 0, item.at < 253_402_300_800_000,
          seen.insert(item.id).inserted
        else { throw Problem.invalid }
        if let old = row.messages[item.id] { if item != old { edited += 1 } } else { added += 1 }
        row.messages[item.id] = item
      }
      if batch.complete {
        let before = row.messages.count
        row.messages = row.messages.filter { seen.contains($0.key) }
        removed += before - row.messages.count
      }
      routes[k] = row
    }
    if batch.complete {
      for (key, r) in routes where r.network == network && !keys.contains(key) {
        removed += r.messages.count
        routes[key]?.messages = [:]
        routes[key]?.photo = nil
        routes[key]?.name = ""
      }
      state.reconciled = Date()
    }
    state.cursor = batch.cursor
    state.updated = Date()
    state.location = location
    sources[network] = state
    if added > 0 { record("received", added) }
    if edited > 0 { record("edited", edited) }
    if removed > 0 { record("deleted", removed) }
    record("sync")
  }
}
