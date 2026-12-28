import CryptoKit
import Darwin
import Foundation
import PeopleSDK

/// One private stdio session. No listener, Keychain lookup or implicit store path.
@main
struct ServiceMain {
  private var permissions = AgentPermissions()
  private var ledger: Ledger
  private let db: MessageDatabase?
  private var lock: FileHandle?

  private static func fixture() throws -> Ledger {
    var state = Ledger()
    for network in ["Instagram", "Telegram"] {
      let items = (1...4).map { n in
        Item(id: String(n), at: Int64(n / 2), mine: false, text: "\(network) fixture \(n)")
      }
      try state.ingest(
        network,
        Batch(
          owner: "fixture",
          chats: [
            ChatRow(id: "demo", name: "Taylor", messages: items)
          ]), mode: "file")
    }
    return state
  }
  private init(args: [String], input: FileHandle) throws {
    if args == ["--fixture"] {
      ledger = try Self.fixture()
      db = nil
      return
    }
    guard args.count == 2, ["--workspace", "--seed", "--history"].contains(args[0]),
      isatty(input.fileDescriptor) == 0
    else { throw Problem.invalid }
    var secret = Data()
    while secret.count < 32 {
      guard let part = try input.read(upToCount: 32 - secret.count), !part.isEmpty else {
        throw Problem.locked
      }
      secret.append(part)
    }
    let url = URL(fileURLWithPath: args[1]).standardizedFileURL
    if args[0] == "--history" {
      db = nil
      let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard attributes.isRegularFile == true, let size = attributes.fileSize,
        size <= 512 * 1024 * 1024
      else { throw Problem.tooLarge }
      ledger = try Recovery.restore(Data(contentsOf: url), secret.base64EncodedString())
      return
    }
    try checkPrivate(url, folder: true)
    // A new workspace must be empty. Never adopt a People app store.
    let marker = url.appendingPathComponent("developer-workspace")
    let fm = FileManager.default
    if !fm.fileExists(atPath: marker.path) {
      guard try fm.contentsOfDirectory(atPath: url.path).isEmpty else { throw Problem.access }
      let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw Problem.access }
      Darwin.close(fd)
    }
    try checkPrivate(marker)
    let fd = open(marker.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Problem.access }
    lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem.busy }
    let key = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: secret),
      info: Data("ohm.people.developer.v1".utf8), outputByteCount: 32)
    let database = try MessageDatabase(directory: url, key: key)
    // The SDK inbox exposes only route metadata. Decrypt bodies upon request.
    ledger = try database.openWindow(limit: 0) {
      args[0] == "--seed" ? try Self.fixture() : Ledger()
    }
    db = database
  }

  private func messages(
    route: String, before: PeopleAPI.Cursor?, limit: Int, search: String?,
    reader: (agent: String, token: UUID)? = nil
  ) throws -> PeopleAPI.Result {
    let query = PeopleAPI.Query.messages(route: route, before: before, limit: limit, search: search)
    func checkedRead(_ state: Ledger) throws -> PeopleAPI.Result {
      if let reader {
        return try permissions.read(query, agent: reader.agent, token: reader.token, in: state)
      }
      return try state.read(query)
    }

    guard let db else { return try checkedRead(ledger) }
    // Validate visibility, grant membership and bounds before opening any history.
    _ = try checkedRead(ledger)
    let grant = reader.flatMap { permissions.grants[$0.token] }
    let interval = grant?.interval
    var cursor = before.map { Item(id: $0.id, at: $0.at, mine: false, text: "") }
    if let interval, let cursor, cursor.at < interval.lowerBound { return .messages([]) }
    if let interval, cursor.map({ $0.at >= interval.upperBound }) ?? true {
      // The exclusive UTC upper bound precedes every nonempty ID at that time.
      cursor = Item(id: "", at: interval.upperBound, mine: false, text: "")
    }
    let needle = search.flatMap { $0.isEmpty ? nil : $0 }
    // Start with exactly the requested page. Grow only for sparse matches.
    var batchSize = limit
    var hits = [String: Item]()
    pages: while hits.count < limit {
      if let grant, grant.until <= .now { throw PeopleAPI.Failure.denied }
      let rows = try db.page(
        room: route, before: cursor, limit: batchSize, since: interval?.lowerBound)
      for item in rows {
        if let interval, !interval.contains(item.at) { throw Problem.corrupt }
        if let needle, !item.text.localizedCaseInsensitiveContains(needle) { continue }
        hits[item.id] = item
        if hits.count == limit { break pages }
      }
      guard rows.count == batchSize, let last = rows.last else { break }
      if let cursor, (last.at, last.id) >= (cursor.at, cursor.id) { throw Problem.corrupt }
      cursor = last
      batchSize = min(200, batchSize * 2)
    }
    // Keep only the result window. Recheck expiry after a long search, and
    // use the same redaction and ordering as the in-memory transport.
    var window = ledger
    window.routes[route]?.messages = hits
    return try checkedRead(window)
  }

  private mutating func dispatch(_ query: PeopleAPI.Query) throws -> PeopleAPI.Result {
    var next = ledger
    var appending = Set<String>()
    switch query {
    case .conversations: return try ledger.read(query)
    case .messages(let route, let before, let limit, let search):
      return try messages(route: route, before: before, limit: limit, search: search)
    case .allow(let agent, let scope, let start, let end, let expires):
      guard start < end else { throw PeopleAPI.Failure.badRequest }
      let grant = try permissions.allow(
        agent, scope: scope, interval: start..<end,
        until: Date(timeIntervalSince1970: Double(expires) / 1000), in: ledger)
      return .allowed(token: grant.id, routes: grant.routes.keys.sorted())
    case .revoke(let token):
      permissions.revoke(token)
      return .revoked
    case .agentPage(let agent, let token, let route, let before, let limit, let search):
      return try messages(
        route: route, before: before, limit: limit, search: search, reader: (agent, token))
    case .ingest(
      let network, let owner, let conversation, let name, let message, let at, let mine, let text,
      let group):
      guard let db else { throw PeopleAPI.Failure.denied }
      guard validNetwork(network), !owner.isEmpty, !conversation.isEmpty,
        !message.isEmpty, !name.isEmpty
      else { throw PeopleAPI.Failure.badRequest }
      let account = digest(network, owner)
      let room = digest(conversation)
      let key = try PeopleAPI.route(network: network, owner: owner, conversation: conversation)
      let item = Item(id: digest(message), at: at, mine: mine, text: text, remoteID: message)
      guard ledger.sources[network].map({ $0.owner == account }) ?? true else {
        throw PeopleAPI.Failure.denied
      }
      if group == true, let prior = ledger.routes[key], prior.remote?.room == nil {
        // Never silently widen the audience of an existing direct thread.
        throw PeopleAPI.Failure.denied
      }
      // A replay can refer to any older row. New events use insert-only
      // persistence, so neither path needs the rest of this conversation.
      if let prior = try db.item(room: key, id: item.id) {
        guard prior == item else { throw PeopleAPI.Failure.badRequest }
        return .saved(revision: ledger.revision)
      }
      appending.insert(key)
      let row = ChatRow(id: room, name: name, messages: [item])
      try next.ingest(network, Batch(owner: account, chats: [row], complete: false), mode: "file")
      if group == true { next.routes[key]?.remote = RemoteDialog(target: room, room: "group") }
    case .link(let first, let second, let identity, let chat):
      guard identity || chat else { throw PeopleAPI.Failure.badRequest }
      try next.link(first, second, mode: identity ? (chat ? .both : .identity) : .chat)
    case .unlink(let id, let identity):
      guard next.routes.values.contains(where: { (identity ? $0.person : $0.chatID) == id })
      else { throw PeopleAPI.Failure.badRequest }
      if identity { next.unlinkIdentity(id) } else { next.splitChats(id) }
    }
    guard let db else { throw PeopleAPI.Failure.denied }
    try db.saveWindow(next, previous: ledger, loadedRooms: [], appending: appending)
    for key in appending { next.routes[key]?.messages = [:] }
    ledger = next
    return .saved(revision: ledger.revision)
  }
  private mutating func respond(_ frame: Data) throws {
    let request = try? JSONDecoder().decode(PeopleAPI.Request.self, from: frame)
    let result: PeopleAPI.Result
    do {
      guard let request else { throw PeopleAPI.Failure.badRequest }
      guard request.version == PeopleAPI.version else { throw PeopleAPI.Failure.unsupported }
      result = try dispatch(request.query)
    } catch let failure as PeopleAPI.Failure {
      result = .failure(failure)
    } catch Problem.invalid {
      result = .failure(.badRequest)
    } catch {
      result = .failure(.unavailable)
    }
    func encode(_ value: PeopleAPI.Result) throws -> Data {
      try JSONEncoder().encode(
        PeopleAPI.Response(version: PeopleAPI.version, id: request?.id, result: value))
    }
    var bytes = try encode(result)
    if bytes.count >= 16_777_216 { bytes = try encode(.failure(.tooLarge)) }
    try FileHandle.standardOutput.write(contentsOf: bytes + Data([10]))
  }
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    let input = FileHandle.standardInput
    do {
      var service = try ServiceMain(args: Array(CommandLine.arguments.dropFirst()), input: input)
      var frame = Data()
      while true {
        let chunk = input.availableData
        if chunk.isEmpty { return }
        for byte in chunk {
          if byte == 10 {
            try service.respond(frame)
            frame.removeAll(keepingCapacity: true)
          } else {
            guard frame.count < 4096 else { throw Problem.tooLarge }
            frame.append(byte)
          }
        }
      }
    } catch {
      try? FileHandle.standardError.write(contentsOf: Data("People service unavailable.\n".utf8))
      exit(1)
    }
  }
}
