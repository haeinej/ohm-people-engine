import CryptoKit
import Foundation
import SQLite3

// All access is serialized by Store. SQLite only sees opaque coordinates,
// ciphertext and row counts. Account state, cursors and messages commit together.
final class MessageDatabase {
  private let db: OpaquePointer
  private let key: SymmetricKey
  private let directory: URL
  private let oldFingerprint: String
  private struct Manifest: Codable {
    var version: Int
    var source: String
    var state: Ledger
    var counts: [String: Int]
  }
  private var marker: URL { directory.appendingPathComponent("people-v2.ready") }
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  init(directory: URL, key: SymmetricKey) throws {
    self.directory = directory
    self.key = key
    let fm = FileManager.default
    let legacy = directory.appendingPathComponent("people.enc")
    if fm.fileExists(atPath: legacy.path) {
      try checkPrivate(legacy)
      oldFingerprint = digestBytes(try Data(contentsOf: legacy, options: .mappedIfSafe))
    } else {
      oldFingerprint = ""
    }
    let path = directory.appendingPathComponent("people-v2.sqlite")
    let exists = fm.fileExists(atPath: path.path)
    if !exists && fm.fileExists(atPath: directory.appendingPathComponent("people-v2.ready").path) {
      throw Problem.corrupt
    }
    for suffix in ["", "-wal", "-shm", "-journal"] {
      let file = URL(fileURLWithPath: path.path + suffix)
      if fm.fileExists(atPath: file.path) { try checkPrivate(file) }
    }
    if !exists {
      let fd = Darwin.open(path.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw Problem.access }
      close(fd)
    }
    var connection: OpaquePointer?
    guard let absolute = Darwin.realpath(directory.path, nil) else { throw Problem.access }
    defer { free(absolute) }
    guard
      sqlite3_open_v2(
        String(cString: absolute) + "/people-v2.sqlite", &connection,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
      let connection
    else {
      sqlite3_close(connection)
      throw Problem.access
    }
    db = connection
    sqlite3_busy_timeout(db, 3000)
    try execute(
      """
      PRAGMA trusted_schema=OFF;
      PRAGMA foreign_keys=ON;
      PRAGMA journal_mode=WAL;
      PRAGMA synchronous=FULL;
      PRAGMA fullfsync=ON;
      PRAGMA secure_delete=ON;
      PRAGMA temp_store=MEMORY;
      CREATE TABLE IF NOT EXISTS manifest (id INTEGER PRIMARY KEY CHECK(id=1),body BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS messages (room TEXT NOT NULL,mid TEXT NOT NULL,body BLOB NOT NULL,PRIMARY KEY(room,mid)) WITHOUT ROWID;
      """)
  }
  deinit { sqlite3_close_v2(db) }
  private func execute(_ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Problem.access }
  }
  private func statement(_ sql: String) throws -> OpaquePointer {
    var result: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK, let result else {
      throw Problem.corrupt
    }
    return result
  }
  private func step(_ s: OpaquePointer) throws -> Bool {
    switch sqlite3_step(s) {
    case SQLITE_ROW: return true
    case SQLITE_DONE: return false
    default: throw Problem.access
    }
  }
  private func blob(_ s: OpaquePointer, _ index: Int32) throws -> Data {
    guard let p = sqlite3_column_blob(s, index) else { throw Problem.corrupt }
    return Data(bytes: p, count: Int(sqlite3_column_bytes(s, index)))
  }
  private func seal<T: Encodable>(_ value: T, _ label: String) throws -> Data {
    guard
      let bytes = try AES.GCM.seal(
        JSONEncoder().encode(value), using: key, authenticating: Data(label.utf8)
      ).combined
    else { throw Problem.corrupt }
    return bytes
  }
  private func decode<T: Decodable>(_ bytes: Data, _ label: String) throws -> T {
    let clear = try AES.GCM.open(
      AES.GCM.SealedBox(combined: bytes), using: key, authenticating: Data(label.utf8))
    return try JSONDecoder().decode(T.self, from: clear)
  }
  private func write(_ s: OpaquePointer, _ fields: [String], _ data: Data? = nil) throws {
    defer {
      sqlite3_reset(s)
      sqlite3_clear_bindings(s)
    }
    for (i, v) in fields.enumerated() {
      guard sqlite3_bind_text(s, Int32(i + 1), v, -1, Self.transient) == SQLITE_OK else {
        throw Problem.access
      }
    }
    if let data {
      guard data.count < Int(Int32.max),
        data.withUnsafeBytes({
          sqlite3_bind_blob(
            s, Int32(fields.count + 1), $0.baseAddress, Int32($0.count), Self.transient)
        }) == SQLITE_OK
      else { throw Problem.access }
    }
    guard try !step(s) else { throw Problem.corrupt }
  }
  private func loadV2() throws -> Ledger? {
    let header = try statement("SELECT body FROM manifest WHERE id=1")
    defer { sqlite3_finalize(header) }
    guard try step(header) else { return nil }
    let meta: Manifest = try decode(blob(header, 0), "manifest.v2")
    guard meta.version == 2, meta.source == oldFingerprint,
      meta.counts.count == meta.state.routes.count
    else { throw Problem.corrupt }
    var state = meta.state
    let rows = try statement("SELECT room,mid,body FROM messages ORDER BY room,mid")
    defer { sqlite3_finalize(rows) }
    while try step(rows) {
      guard let r = sqlite3_column_text(rows, 0), let i = sqlite3_column_text(rows, 1) else {
        throw Problem.corrupt
      }
      let room = String(cString: r)
      let mid = String(cString: i)
      guard state.routes[room] != nil else { throw Problem.corrupt }
      let item: Item = try decode(blob(rows, 2), "message.v2/" + room + "/" + mid)
      guard item.id == mid else { throw Problem.corrupt }
      state.routes[room]?.messages[mid] = item
    }
    guard state.routes.allSatisfy({ meta.counts[$0.key] == $0.value.messages.count }) else {
      throw Problem.corrupt
    }
    try state.validate()
    return state
  }
  // v3 keeps the same file and key. The header authenticates the row inventory.
  // Capturing the ciphertext also lets us reject a stale writer before any edits.
  private var openedHeader: Data?
  private typealias Inventory = [String: [String: String]]
  private var inventory: Inventory = [:]
  private struct Header: Codable {
    var pageRoots: [String: String]? = nil  // absent on pre-index v3 stores
    let source: String
    let root: String
    let state: Ledger  // revision, bounded audit log and empty collections
  }
  private enum Row: Codable {
    case account(String, Source, Credentials?, [String], [String: [String]])
    case cursor(String, Int64, Date?, Date?)
    case checkpoint(String, String, Checkpoint?, String?)
    case identity(UUID, String, String?, Int?)
    case person(UUID)
    case link(UUID)
    case conversation(String, RemoteDialog?, Int)
    case participant(String, String, String)
    case chat(UUID, explicit: Bool)
    case receipt(Int?, Int?)
    case draft(String)
    case preference(Bool?, Bool?)
    case pending(Int, PendingSend)
  }
  // Dependency order matters on read. All interpolated identifiers come from
  // these constants and never from bridge data or the database.
  private static let tables = [
    "accounts", "sync_cursors", "conversations", "identities", "people",
    "identity_links", "participants", "conversation_links", "receipts",
    "drafts", "preferences", "outbox",
  ]
  private static let children = ["attachments", "reactions", "message_versions"]
  private func install() throws {
    for name in Self.tables {
      try execute("CREATE TABLE \(name) (id TEXT PRIMARY KEY, body BLOB NOT NULL) WITHOUT ROWID")
    }
    for name in Self.children {
      try execute(
        """
        CREATE TABLE \(name) (
            room TEXT NOT NULL, mid TEXT NOT NULL, body BLOB NOT NULL,
            PRIMARY KEY(room,mid),
            FOREIGN KEY(room,mid) REFERENCES messages(room,mid) ON DELETE CASCADE
        ) WITHOUT ROWID
        """)
    }
    try execute("PRAGMA user_version=3")
  }

  private func header() throws -> Data? {
    let query = try statement("SELECT body FROM manifest WHERE id=1")
    defer { sqlite3_finalize(query) }
    return try step(query) ? blob(query, 0) : nil
  }

  private func root(_ index: Inventory) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return digestBytes(try encoder.encode(index))
  }

  // Encode rows separately, so an outbox transition never rewrites credentials,
  // photos, membership or another conversation's sync progress.
  private func project(
    _ state: Ledger, counts: [String: Int] = [:], emit: (String, String, Row) throws -> Void
  ) throws {
    guard state.live?.keys.allSatisfy({ state.sources[$0] != nil }) != false else {
      throw Problem.corrupt
    }
    for (name, var source) in state.sources {
      let id = digest("account", name, source.owner)
      try emit("sync_cursors", id, .cursor(name, source.cursor, source.updated, source.reconciled))
      source.cursor = 0
      source.updated = nil
      source.reconciled = nil
      var auth = state.live?[name]
      if let live = auth {
        for target in Set(live.checkpoints.keys).union(live.after.keys) {
          try emit(
            "sync_cursors", digest(id, target),
            .checkpoint(name, target, live.checkpoints[target], live.after[target]))
        }
      }
      // Sets encode in random order. Keep a canonical on-disk representation.
      let blocked = auth?.blocked.sorted() ?? []
      let deleted = auth?.deleted.mapValues { $0.sorted() } ?? [:]
      auth?.blocked = []
      auth?.deleted = [:]
      auth?.checkpoints = [:]
      auth?.after = [:]
      try emit("accounts", id, .account(name, source, auth, blocked, deleted))
    }
    var people = Set<UUID>()
    for (room, route) in state.routes {
      guard room.utf8.count == 64,
        room.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { throw Problem.corrupt }
      var remote = route.remote
      if let members = remote?.members {
        for (id, name) in members {
          try emit("participants", digest(room, id), .participant(room, id, name))
        }
        remote?.members = [:]
      }
      if let info = remote?.info {
        if info.unread != nil || info.readMax != nil {
          try emit("receipts", room, .receipt(info.unread, info.readMax))
        }
        if let draft = info.draft { try emit("drafts", room, .draft(draft)) }
        if info.pinned != nil || info.archived != nil {
          try emit("preferences", room, .preference(info.pinned, info.archived))
        }
        remote?.info = RemoteDialog.Info(room: info.room, participants: info.participants)
      }
      try emit(
        "conversations", room,
        .conversation(route.network, remote, counts[room] ?? route.messages.count))
      try emit("identities", room, .identity(route.original, route.name, route.photo, route.tint))
      if people.insert(route.person).inserted {
        try emit("people", digest(route.person.uuidString), .person(route.person))
      }
      try emit("identity_links", room, .link(route.person))
      try emit("conversation_links", room, .chat(route.chatID, explicit: route.chat != nil))
    }
    for (i, job) in (state.outbox ?? []).enumerated() {
      try emit("outbox", job.key, .pending(i, job))
    }
  }

  private func writeMetadata(_ state: Ledger, counts: [String: Int]) throws -> Inventory {
    var next: Inventory = [:]
    var inserts: [String: OpaquePointer] = [:]
    defer { for query in inserts.values { sqlite3_finalize(query) } }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    try project(state, counts: counts) { name, id, row in
      let clear = try encoder.encode(row)
      let fingerprint = digestBytes(clear)
      guard next[name, default: [:]].updateValue(fingerprint, forKey: id) == nil else {
        throw Problem.corrupt
      }
      if inventory[name]?[id] == fingerprint { return }
      let aad = Data("v3/\(name)/\(id)".utf8)
      guard let body = try AES.GCM.seal(clear, using: key, authenticating: aad).combined else {
        throw Problem.corrupt
      }
      let put = try inserts[name] ?? statement("INSERT OR REPLACE INTO \(name) VALUES(?,?)")
      inserts[name] = put
      try write(put, [id], body)
    }
    for name in Self.tables {
      guard let old = inventory[name] else { continue }
      let remove = try statement("DELETE FROM \(name) WHERE id=?")
      defer { sqlite3_finalize(remove) }
      for id in old.keys where next[name]?[id] == nil { try write(remove, [id]) }
    }
    return next
  }

  private func readMetadata(_ state: inout Ledger) throws -> (Inventory, [String: Int]) {
    var index: Inventory = [:]
    var counts: [String: Int] = [:]
    var pending: [Int: PendingSend] = [:]
    var people = Set<UUID>()
    for name in Self.tables {
      let query = try statement("SELECT id,body FROM \(name)")
      defer { sqlite3_finalize(query) }
      while try step(query) {
        guard let raw = sqlite3_column_text(query, 0) else { throw Problem.corrupt }
        let id = String(cString: raw)
        guard id.utf8.count == 64, sqlite3_column_bytes(query, 0) == 64 else {
          throw Problem.corrupt
        }
        let box = try AES.GCM.SealedBox(combined: blob(query, 1))
        let clear = try AES.GCM.open(box, using: key, authenticating: Data("v3/\(name)/\(id)".utf8))
        index[name, default: [:]][id] = digestBytes(clear)
        switch try JSONDecoder().decode(Row.self, from: clear) {
        case .account(let provider, let source, let auth, let blocked, let deleted):
          state.sources[provider] = source
          state.live?[provider] = auth
          state.live?[provider]?.blocked = Set(blocked)
          state.live?[provider]?.deleted = deleted.mapValues { Set($0) }
        case .cursor(let provider, let cursor, let updated, let reconciled):
          state.sources[provider]?.cursor = cursor
          state.sources[provider]?.updated = updated
          state.sources[provider]?.reconciled = reconciled
        case .checkpoint(let provider, let target, let checkpoint, let after):
          state.live?[provider]?.checkpoints[target] = checkpoint
          state.live?[provider]?.after[target] = after
        case .conversation(let provider, let remote, let count):
          state.routes[id] = Route(
            network: provider, person: UUID(), name: "", messages: [:], remote: remote)
          counts[id] = count
        case .identity(let original, let name, let photo, let tint):
          state.routes[id]?.original = original
          state.routes[id]?.name = name
          state.routes[id]?.photo = photo
          state.routes[id]?.tint = tint
        case .person(let person):
          people.insert(person)
        case .link(let person):
          guard people.contains(person) else { throw Problem.corrupt }
          state.routes[id]?.person = person
        case .chat(let chat, let explicit):
          state.routes[id]?.chat = explicit ? chat : nil
          guard state.routes[id]?.chatID == chat else { throw Problem.corrupt }
        case .participant(let room, let sender, let display):
          state.routes[room]?.remote?.members?[sender] = display
        case .receipt(let unread, let readMax):
          state.routes[id]?.remote?.info?.unread = unread
          state.routes[id]?.remote?.info?.readMax = readMax
        case .draft(let draft):
          state.routes[id]?.remote?.info?.draft = draft
        case .preference(let pinned, let archived):
          state.routes[id]?.remote?.info?.pinned = pinned
          state.routes[id]?.remote?.info?.archived = archived
        case .pending(let i, let job):
          guard pending.updateValue(job, forKey: i) == nil else { throw Problem.corrupt }
        }
      }
    }
    for i in 0..<pending.count {
      guard let job = pending[i], state.outbox != nil else { throw Problem.corrupt }
      state.outbox?.append(job)
    }
    return (index, counts)
  }

  // Sidecar digests bind optional rows to the exact message revision. Skipping
  // edit history by default avoids retaining deleted text after a server edit.
  private struct Message: Codable {
    var item: Item
    var attachment: String?
    var reactions: String?
    var version: String?
  }
  private struct Version: Codable {
    let revision: Int64
    let observed: Date
  }

  private func writeMessages(_ state: Ledger, previous: Ledger, appending: Set<String>) throws
    -> [String: String]
  {
    var roots = pageRoots
    let put = try statement("INSERT INTO messages VALUES(?,?,?)")
    defer { sqlite3_finalize(put) }
    let remove = try statement("DELETE FROM messages WHERE room=? AND mid=?")
    defer { sqlite3_finalize(remove) }
    let forget = try statement("DELETE FROM messages WHERE room=?")
    defer { sqlite3_finalize(forget) }
    var children: [String: OpaquePointer] = [:]
    defer { for query in children.values { sqlite3_finalize(query) } }
    for room in previous.routes.keys where state.routes[room] == nil {
      try write(forget, [room])
      guard Int(sqlite3_changes(db)) == previous.routes[room]?.messages.count else {
        throw Problem.corrupt
      }
      try clearBlocks(room)
      roots[room] = nil
    }
    for (room, route) in state.routes {
      let before = previous.routes[room]?.messages ?? [:]
      if before == route.messages { continue }
      if appending.contains(room) {
        guard before.allSatisfy({ route.messages[$0.key] == $0.value }) else {
          throw Problem.corrupt
        }
      }
      var added: [Entry] = []
      var removed: [Position] = []
      for (id, item) in before where route.messages[id] == nil {
        removed.append(Position(item))
        try write(remove, [room, digest(id)])
        guard sqlite3_changes(db) == 1 else { throw Problem.corrupt }
      }
      for (id, item) in route.messages where before[id] != item {
        let mid = digest(id)
        let address = "/\(room)/\(mid)"
        var row = Message(item: item)
        var extras: [(String, Data)] = []
        if let file = item.file {
          let bytes = try seal(file, "v3/attachments" + address)
          row.item.file = nil
          row.attachment = digestBytes(bytes)
          extras.append(("attachments", bytes))
        }
        if let reactions = item.reactions {
          let bytes = try seal(reactions, "v3/reactions" + address)
          row.item.reactions = nil
          row.reactions = digestBytes(bytes)
          extras.append(("reactions", bytes))
        }
        if let prior = before[id] {
          removed.append(Position(prior))
          let bytes = try seal(
            Version(revision: state.revision, observed: Date()), "v3/message_versions" + address)
          row.version = digestBytes(bytes)
          extras.append(("message_versions", bytes))
          try write(remove, [room, mid])  // cascades to any old sidecars
          guard sqlite3_changes(db) == 1 else { throw Problem.corrupt }
        }
        let body = try seal(row, "v3/messages" + address)
        try write(put, [room, mid], body)
        added.append(Entry(key: Position(item), hash: digestBytes(body)))
        for (name, bytes) in extras {
          let insert = try children[name] ?? statement("INSERT INTO \(name) VALUES(?,?,?)")
          children[name] = insert
          try write(insert, [room, mid], bytes)
        }
      }
      roots[room] = try updateBlocks(
        room, old: roots[room], count: messageCounts[room] ?? 0, removed: removed, added: added)
    }
    return roots
  }

  // No plaintext chronological key. A room's authenticated directory locates
  // encrypted blocks by their inclusive upper bound. The manifest commits to
  // each directory, each block to the exact sealed message revisions.
  private static let blockSize = 128
  private(set) var pageRoots: [String: String] = [:]
  private(set) var messageCounts: [String: Int] = [:]

  private struct Position: Comparable, Hashable, Codable {
    let at: Int64
    let id: String
    init(_ item: Item) {
      at = item.at
      id = item.id
    }
    static func < (a: Position, b: Position) -> Bool { (a.at, a.id) < (b.at, b.id) }
  }
  private struct Entry: Codable {
    let key: Position
    let hash: String
  }
  private struct Block: Codable {
    let end: Position
    let count: Int
    let hash: String
  }
  private func installBlocks() throws {
    try execute(
      """
      CREATE TABLE IF NOT EXISTS timeline (
          room TEXT NOT NULL, block TEXT NOT NULL, body BLOB NOT NULL,
          PRIMARY KEY(room,block)
      ) WITHOUT ROWID;
      DELETE FROM timeline;
      """)
  }
  private func clearBlocks(_ room: String) throws {
    let remove = try statement("DELETE FROM timeline WHERE room=?")
    defer { sqlite3_finalize(remove) }
    try write(remove, [room])
  }
  private func find(_ query: OpaquePointer, _ room: String, _ id: String) throws -> Bool {
    guard sqlite3_bind_text(query, 1, room, -1, Self.transient) == SQLITE_OK,
      sqlite3_bind_text(query, 2, id, -1, Self.transient) == SQLITE_OK
    else { throw Problem.access }
    return try step(query)
  }
  private func readBlock<T: Decodable>(_ room: String, _ name: String, hash: String) throws -> T {
    let query = try statement("SELECT body FROM timeline WHERE room=? AND block=?")
    defer { sqlite3_finalize(query) }
    guard try find(query, room, name) else { throw Problem.corrupt }
    let body = try blob(query, 0)
    guard digestBytes(body) == hash else { throw Problem.corrupt }
    return try decode(body, "v3/timeline/" + room)
  }
  private func blocks(_ room: String, _ root: String?, count: Int) throws -> [Block] {
    guard let root else {
      guard count == 0 else { throw Problem.corrupt }
      return []
    }
    let list: [Block] = try readBlock(room, "directory", hash: root)
    guard !list.isEmpty, list.allSatisfy({ (1...Self.blockSize).contains($0.count) }),
      list.reduce(0, { $0 + $1.count }) == count,
      zip(list, list.dropFirst()).allSatisfy({ $0.end < $1.end })
    else { throw Problem.corrupt }
    return list
  }
  private func entries(_ room: String, _ list: [Block], _ i: Int) throws -> [Entry] {
    let ref = list[i]
    let page: [Entry] = try readBlock(room, ref.hash, hash: ref.hash)
    guard page.count == ref.count, page.last?.key == ref.end,
      i == 0 || list[i - 1].end < page[0].key,
      zip(page, page.dropFirst()).allSatisfy({ $0.key < $1.key })
    else { throw Problem.corrupt }
    return page
  }
  private func bucket(_ key: Position, in list: [Block]) -> Int {
    var low = 0
    var high = list.count
    while low < high {
      let mid = low + (high - low) / 2
      if list[mid].end < key { low = mid + 1 } else { high = mid }
    }
    return list.isEmpty ? 0 : min(low, list.count - 1)
  }

  // Touch only affected blocks, including both ends of a timestamp edit.
  private func updateBlocks(
    _ room: String, old: String?, count: Int, removed: [Position], added: [Entry]
  ) throws -> String? {
    let list = try blocks(room, old, count: count)
    let drops = Dictionary(grouping: removed) { bucket($0, in: list) }
    let puts = Dictionary(grouping: added) { bucket($0.key, in: list) }
    let remove = try statement("DELETE FROM timeline WHERE room=? AND block=?")
    defer { sqlite3_finalize(remove) }
    let put = try statement("INSERT OR REPLACE INTO timeline VALUES(?,?,?)")
    defer { sqlite3_finalize(put) }
    var next: [Block] = []
    for i in 0..<max(1, list.count) {
      if drops[i] == nil && puts[i] == nil {
        if !list.isEmpty { next.append(list[i]) }
        continue
      }
      var items: [Entry] = []
      if !list.isEmpty {
        items = try entries(room, list, i)
        try write(remove, [room, list[i].hash])
      }
      if let keys = drops[i] {
        let remove = Set(keys)
        let size = items.count
        items.removeAll { remove.contains($0.key) }
        guard size - items.count == keys.count else { throw Problem.corrupt }
      }
      items.append(contentsOf: puts[i] ?? [])
      items.sort { $0.key < $1.key }
      guard zip(items, items.dropFirst()).allSatisfy({ $0.key < $1.key }) else {
        throw Problem.corrupt
      }
      // Balance splits. Prepending to a full block must not leave one
      // tiny block per incoming item when importing older history.
      guard !items.isEmpty else { continue }
      let parts = (items.count + Self.blockSize - 1) / Self.blockSize
      let width = (items.count + parts - 1) / parts
      for start in stride(from: 0, to: items.count, by: width) {
        let stop = min(items.count, start + width)
        let bytes = try seal(Array(items[start..<stop]), "v3/timeline/" + room)
        let hash = digestBytes(bytes)
        try write(put, [room, hash], bytes)
        next.append(Block(end: items[stop - 1].key, count: stop - start, hash: hash))
      }
    }
    if next.isEmpty {
      try clearBlocks(room)
      return nil
    }
    let body = try seal(next, "v3/timeline/" + room)
    try write(put, [room, "directory"], body)
    return digestBytes(body)
  }

  private static let joined = """
    SELECT m.mid,m.body,a.body,r.body,v.body FROM messages m
    LEFT JOIN attachments a USING(room,mid)
    LEFT JOIN reactions r USING(room,mid)
    LEFT JOIN message_versions v USING(room,mid)
    WHERE m.room=?
    """
  private func readMessage(_ rows: OpaquePointer, room: String) throws -> (Item, Entry) {
    guard let raw = sqlite3_column_text(rows, 0), sqlite3_column_bytes(rows, 0) == 64 else {
      throw Problem.corrupt
    }
    let mid = String(cString: raw)
    let address = "/\(room)/\(mid)"
    let body = try blob(rows, 1)
    let row: Message = try decode(body, "v3/messages" + address)
    var item = row.item
    guard digest(item.id) == mid else { throw Problem.corrupt }
    func child<T: Decodable>(_ column: Int32, _ name: String, _ expected: String?) throws -> T? {
      guard let expected else {
        guard sqlite3_column_type(rows, column) == SQLITE_NULL else { throw Problem.corrupt }
        return nil
      }
      let bytes = try blob(rows, column)
      guard digestBytes(bytes) == expected else { throw Problem.corrupt }
      return try decode(bytes, "v3/" + name + address)
    }
    item.file = try child(2, "attachments", row.attachment)
    item.reactions = try child(3, "reactions", row.reactions)
    let _: Version? = try child(4, "message_versions", row.version)
    return (item, Entry(key: Position(item), hash: digestBytes(body)))
  }

  // An older v3 binary may have rewritten the manifest without pageRoots.
  // Authenticate its messages and sidecars once, without rewriting either.
  private func buildBlocks(_ counts: [String: Int]) throws -> [String: String] {
    try installBlocks()
    var roots: [String: String] = [:]
    let rows = try statement(Self.joined)
    defer { sqlite3_finalize(rows) }
    for (room, count) in counts where count > 0 {
      guard sqlite3_bind_text(rows, 1, room, -1, Self.transient) == SQLITE_OK else {
        throw Problem.access
      }
      var added: [Entry] = []
      while try step(rows) {
        added.append(try readMessage(rows, room: room).1)
      }
      sqlite3_reset(rows)
      guard added.count == count else { throw Problem.corrupt }
      roots[room] = try updateBlocks(room, old: nil, count: 0, removed: [], added: added)
    }
    return roots
  }
  private func auditCounts(_ counts: [String: Int]) throws {
    let query = try statement("SELECT count(*) FROM messages")
    defer { sqlite3_finalize(query) }
    guard try step(query), sqlite3_column_int64(query, 0) == counts.values.reduce(0, +) else {
      throw Problem.corrupt
    }
  }
  private func readPage(
    _ room: String, before: Position?, limit: Int, since: Int64? = nil, root: String?, count: Int
  ) throws -> [Item] {
    guard count > 0, limit > 0 else { return [] }
    let list = try blocks(room, root, count: count)
    let rows = try statement(Self.joined + " AND m.mid=?")
    defer { sqlite3_finalize(rows) }
    let start = before.map { bucket($0, in: list) } ?? (list.count - 1)
    var result: [Item] = []
    for i in stride(from: start, through: 0, by: -1) {
      for entry in try entries(room, list, i).reversed() {
        if let before, entry.key >= before { continue }
        if let since, entry.key.at < since { return result }
        guard try find(rows, room, digest(entry.key.id)) else { throw Problem.corrupt }
        let (item, actual) = try readMessage(rows, room: room)
        sqlite3_reset(rows)
        guard actual.hash == entry.hash, actual.key == entry.key else { throw Problem.corrupt }
        result.append(item)
        if result.count == limit { return result }
      }
    }
    return result
  }
  // For an explicit whole-room read, scan the clustered (room,mid) rows
  // once. Verify each against the same authenticated index as a page.
  private func fullRoom(_ room: String, root: String?, count: Int) throws -> [String: Item] {
    let list = try blocks(room, root, count: count)
    var expected: [Position: String] = [:]
    expected.reserveCapacity(count)
    for i in list.indices {
      for entry in try entries(room, list, i) { expected[entry.key] = entry.hash }
    }
    let rows = try statement(Self.joined)
    defer { sqlite3_finalize(rows) }
    guard sqlite3_bind_text(rows, 1, room, -1, Self.transient) == SQLITE_OK else {
      throw Problem.access
    }
    var items: [String: Item] = [:]
    items.reserveCapacity(count)
    while try step(rows) {
      let (item, entry) = try readMessage(rows, room: room)
      guard expected.removeValue(forKey: entry.key) == entry.hash,
        items.updateValue(item, forKey: item.id) == nil
      else { throw Problem.corrupt }
    }
    guard expected.isEmpty && items.count == count else { throw Problem.corrupt }
    return items
  }
  private func hydrate(
    _ rooms: Set<String>, state: inout Ledger, roots: [String: String],
    counts: [String: Int], limit: Int?
  ) throws {
    for room in rooms {
      guard let count = counts[room] else { continue }
      guard state.routes[room] != nil else { throw Problem.corrupt }
      guard let limit else {
        state.routes[room]?.messages = try fullRoom(room, root: roots[room], count: count)
        continue
      }
      let size = min(count, limit)
      let page = try readPage(room, before: nil, limit: size, root: roots[room], count: count)
      var items: [String: Item] = [:]
      for item in page { items[item.id] = item }
      guard items.count == size else { throw Problem.corrupt }
      state.routes[room]?.messages = items
    }
  }
  // A single read transaction pins the manifest and all its referenced rows.
  private func snapshot<T>(_ body: () throws -> T) throws -> T {
    try execute("BEGIN")
    do {
      guard let openedHeader, try header() == openedHeader else { throw Problem.busy }
      let result = try body()
      try execute("COMMIT")
      return result
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }
  func page(room: String, before: Item?, limit: Int, since: Int64? = nil) throws -> [Item] {
    guard (1...1000).contains(limit) else { throw Problem.invalid }
    return try snapshot {
      try readPage(
        room, before: before.map(Position.init), limit: limit, since: since, root: pageRoots[room],
        count: messageCounts[room] ?? 0)
    }
  }
  // A lookup hint only. Callers authenticate matching rooms before edits,
  // and strict INSERT still rejects any unanticipated collision.
  func matchingRooms(_ candidates: Set<String>, ids: Set<String>) throws -> Set<String> {
    guard !ids.isEmpty, !candidates.isEmpty else { return [] }
    let coordinates = ids.map { digest($0) }
    return try snapshot {
      let query = try statement("SELECT 1 FROM messages WHERE room=? AND mid=?")
      defer { sqlite3_finalize(query) }
      var matches = Set<String>()
      for room in candidates where (messageCounts[room] ?? 0) > 0 {
        for mid in coordinates {
          let found = try find(query, room, mid)
          sqlite3_reset(query)
          if found {
            matches.insert(room)
            break
          }
        }
      }
      return matches
    }
  }

  func item(room: String, id: String) throws -> Item? {
    try snapshot {
      guard let count = messageCounts[room], count > 0 else { return nil }
      let rows = try statement(Self.joined + " AND m.mid=?")
      defer { sqlite3_finalize(rows) }
      guard try find(rows, room, digest(id)) else { return nil }
      let (item, actual) = try readMessage(rows, room: room)
      let list = try blocks(room, pageRoots[room], count: count)
      let block = try entries(room, list, bucket(actual.key, in: list))
      guard item.id == id, block.contains(where: { $0.key == actual.key && $0.hash == actual.hash })
      else { throw Problem.corrupt }
      return item
    }
  }
  func loadRooms(_ rooms: Set<String>, into state: inout Ledger) throws {
    var next = state
    try snapshot {
      try hydrate(rooms, state: &next, roots: pageRoots, counts: messageCounts, limit: nil)
    }
    state = next
  }

  private func putHeader(_ manifest: Header) throws -> Data {
    let data = try seal(manifest, "manifest.v3")
    let insert = try statement("INSERT OR REPLACE INTO manifest VALUES(1,?)")
    defer { sqlite3_finalize(insert) }
    try write(insert, [], data)
    guard try header() == data else { throw Problem.corrupt }
    return data
  }
  private struct Commit {
    let data: Data
    let index: Inventory
    let roots: [String: String]
    let counts: [String: Int]
  }
  private func publish(_ commit: Commit) {
    inventory = commit.index
    pageRoots = commit.roots
    messageCounts = commit.counts
    openedHeader = commit.data
  }
  private func readV3(_ encrypted: Data, limit: Int?) throws -> (Ledger, Commit) {
    var manifest: Header = try decode(encrypted, "manifest.v3")
    guard manifest.source == oldFingerprint else { throw Problem.corrupt }
    var state = manifest.state
    let (index, counts) = try readMetadata(&state)
    guard try root(index) == manifest.root, Set(counts.keys) == Set(state.routes.keys),
      counts.values.allSatisfy({ $0 >= 0 })
    else { throw Problem.corrupt }
    if limit == nil || manifest.pageRoots == nil { try auditCounts(counts) }
    var data = encrypted
    if manifest.pageRoots == nil {
      manifest.pageRoots = try buildBlocks(counts)
      data = try putHeader(manifest)
    }
    guard let roots = manifest.pageRoots,
      Set(roots.keys) == Set(counts.filter({ $0.value > 0 }).keys)
    else { throw Problem.corrupt }
    try hydrate(Set(counts.keys), state: &state, roots: roots, counts: counts, limit: limit)
    try state.validate()
    return (state, Commit(data: data, index: index, roots: roots, counts: counts))
  }

  private func store(
    _ state: Ledger, previous: Ledger, counts: [String: Int], appending: Set<String> = [],
    verify: Bool
  ) throws -> Commit {
    let next = try writeMetadata(state, counts: counts)
    let roots = try writeMessages(state, previous: previous, appending: appending)
    var audit = state
    audit.routes = [:]
    audit.sources = [:]
    audit.live = state.live == nil ? nil : [:]
    audit.outbox = state.outbox == nil ? nil : []
    let data = try putHeader(
      Header(pageRoots: roots, source: oldFingerprint, root: root(next), state: audit))
    if verify {
      let (snapshot, _) = try readV3(data, limit: nil)
      guard snapshot.routes.count == state.routes.count,
        snapshot.routes.allSatisfy({ state.routes[$0.key]?.messages == $0.value.messages })
      else { throw Problem.corrupt }
      var projected: Inventory = [:]
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      try project(snapshot) { name, id, row in
        projected[name, default: [:]][id] = digestBytes(try encoder.encode(row))
      }
      guard projected == next else { throw Problem.corrupt }
    }
    return Commit(data: data, index: next, roots: roots, counts: counts)
  }

  func open(legacy: () throws -> Ledger) throws -> Ledger {
    try start(limit: nil, legacy: legacy)
  }
  func openWindow(limit: Int, existingIndexOnly: Bool = false, legacy: () throws -> Ledger) throws
    -> Ledger
  {
    guard (0...1000).contains(limit) else { throw Problem.invalid }
    return try start(limit: limit, existingIndexOnly: existingIndexOnly, legacy: legacy)
  }
  private func start(limit: Int?, existingIndexOnly: Bool = false, legacy: () throws -> Ledger)
    throws -> Ledger
  {
    guard openedHeader == nil else { throw Problem.busy }
    let found = FileManager.default.fileExists(atPath: marker.path)
    try execute("BEGIN IMMEDIATE")
    var committed = false
    defer { if !committed { try? execute("ROLLBACK") } }
    let version = try statement("PRAGMA user_version")
    defer { sqlite3_finalize(version) }
    guard try step(version) else { throw Problem.corrupt }
    let format = sqlite3_column_int(version, 0)
    sqlite3_reset(version)
    var state: Ledger
    let commit: Commit
    if existingIndexOnly {
      guard found, format == 3, let raw = try header() else { throw Problem.locked }
      let manifest: Header = try decode(raw, "manifest.v3")
      guard manifest.pageRoots != nil else { throw Problem.locked }
    }
    switch format {
    case 0:
      // v2 had no SQLite user_version. Authenticate before modifying it.
      if let snapshot = try loadV2() {
        state = snapshot
      } else {
        let rows = try statement("SELECT 1 FROM messages LIMIT 1")
        defer { sqlite3_finalize(rows) }
        guard !found, try !step(rows) else { throw Problem.corrupt }
        state = try legacy()
        try state.validate()
      }
      try install()
      try installBlocks()
      try execute("DELETE FROM messages")
      let counts = state.routes.mapValues { $0.messages.count }
      commit = try store(state, previous: Ledger(), counts: counts, verify: true)
      if let limit {
        try hydrate(
          Set(counts.keys), state: &state, roots: commit.roots, counts: counts, limit: limit)
      }
    case 3:
      guard let current = try header() else { throw Problem.corrupt }
      (state, commit) = try readV3(current, limit: limit)
    default:
      throw Problem.corrupt
    }
    try execute("COMMIT")
    committed = true
    if !found || format == 0 { try atomicSave(Data("3".utf8), to: marker) }
    publish(commit)
    return state
  }

  func save(_ state: Ledger, previous: Ledger, verify: Bool = false) throws {
    try persist(
      state, previous: previous, loadedRooms: Set(previous.routes.keys), appending: [],
      verify: verify)
  }
  func saveWindow(
    _ state: Ledger, previous: Ledger, loadedRooms: Set<String>, appending: Set<String> = []
  ) throws {
    try persist(
      state, previous: previous, loadedRooms: loadedRooms, appending: appending, verify: false)
  }
  private func persist(
    _ state: Ledger, previous: Ledger, loadedRooms: Set<String>, appending: Set<String>,
    verify: Bool
  ) throws {
    try state.validate(previous: previous)
    guard appending.isDisjoint(with: loadedRooms), appending.isSubset(of: state.routes.keys),
      Set(previous.routes.keys) == Set(messageCounts.keys)
    else { throw Problem.corrupt }
    var counts = state.routes.mapValues { $0.messages.count }
    for (room, count) in messageCounts {
      if loadedRooms.contains(room) {
        guard previous.routes[room]?.messages.count == count else { throw Problem.corrupt }
      } else if appending.contains(room) {
        // The preview must remain intact. New IDs use strict INSERT,
        // so collisions with unseen history roll back the entire change.
        guard let old = previous.routes[room], let new = state.routes[room],
          old.messages.count <= count, old.messages.count <= new.messages.count
        else { throw Problem.corrupt }
        counts[room] = count + (new.messages.count - old.messages.count)
      } else {
        guard state.routes[room]?.messages == previous.routes[room]?.messages else {
          throw Problem.corrupt
        }
        counts[room] = count
      }
    }
    try execute("BEGIN IMMEDIATE")
    var committed = false
    defer { if !committed { try? execute("ROLLBACK") } }
    guard let openedHeader, try header() == openedHeader else { throw Problem.busy }
    let commit = try store(
      state, previous: previous, counts: counts, appending: appending, verify: verify)
    try execute("COMMIT")
    committed = true
    publish(commit)
  }
}
