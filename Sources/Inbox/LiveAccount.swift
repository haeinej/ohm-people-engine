import AppKit
import CryptoKit
import Foundation
import Observation
import PeopleBridges
import PeopleSDK

typealias Object = [String: Any]

struct ChallengeField: Decodable, Identifiable {
  let id, name, kind, initial: String
  let Optional: Bool
  let Options, Labels: [String]?
  enum CodingKeys: String, CodingKey {
    case id = "ID"
    case name = "Name"
    case kind = "Type"
    case initial = "Default"
    case Optional, Options, Labels
  }
}

struct SendIntent: Identifiable {
  let id = UUID()
  let generation: UUID
  let owner: String
  let provider: BridgeProvider
  let room: LiveRoom
  let text: String
}

@MainActor @Observable
final class LiveAccount: Identifiable {
  let provider: BridgeProvider
  nonisolated var id: String { provider.rawValue }
  let root: URL
  var status = "Not connected"
  var fieldValues = [String: String]()
  var fields = [ChallengeField]()
  var qr: Data?
  var qrText: String?
  var code: String?
  var web: WebLogin?
  var passwordRequired = false
  var joining = false
  var connected = false
  var refreshing = false
  var owner = ""
  var rooms = [LiveRoom]()
  var selected: String?
  var messages = [PeopleAPI.Message]()
  var more = false
  var draft = ""
  var deliveryTask: Task<Void, Never>?
  var usedApprovals = Set<UUID>()
  var sending: UUID?
  var delivery = ""
  var warning: String?
  var blocked = Set<String>()
  var generation = UUID()
  var stream: DeviceStream?
  var session: Data?
  var profile: URL?
  var store: LiveStore?
  var direct: DirectChannel?
  var worker: BridgeConnection?
  var listener: Task<Void, Never>?
  var poller: Task<Void, Never>?
  var expiry: Task<Void, Never>?
  var checkpoints = [String: Object]()
  var pendingFrames = [Data]()
  var pageRequest: BridgeConnection?
  var activeSend: BridgeConnection?
  var lastRead = UUID()
  var nextPoll = Date.distantPast
  var room: LiveRoom? { rooms.first { $0.id == selected } }
  var workerDirectory: URL { root.appendingPathComponent(".build/bridges") }
  var executable: URL {
    if provider == .telegram { return root.appendingPathComponent(".venv/bin/python3") }
    return workerDirectory.appendingPathComponent(provider.embeddedID == nil ? id : "Embedded")
  }

  init(_ provider: BridgeProvider, root: URL) {
    self.provider = provider
    self.root = root
  }

  func check(_ ticket: UUID) throws {
    try Task.checkCancellation()
    guard generation == ticket else { throw BridgeError.disconnected }
  }

  func clearChallenge() {
    fields = []
    fieldValues = [:]
    qr = nil
    qrText = nil
    code = nil
    web = nil
    passwordRequired = false
  }

  @discardableResult func stop(_ reason: String = "Disconnected") -> Task<Void, Never> {
    generation = UUID()
    deliveryTask?.cancel()
    deliveryTask = nil
    usedApprovals = []
    listener?.cancel()
    poller?.cancel()
    expiry?.cancel()
    listener = nil
    poller = nil
    expiry = nil
    if sending != nil { delivery = "Delivery unknown. Check the original app before retrying." }
    sending = nil
    joining = false
    connected = false
    refreshing = false
    owner = ""
    draft = ""
    rooms = []
    messages = []
    selected = nil
    more = false
    blocked = []
    clearChallenge()
    session = nil
    direct = nil
    stream = nil
    checkpoints = [:]
    pendingFrames = []
    nextPoll = .distantPast
    let child = worker
    let page = pageRequest
    let sender = activeSend
    let inbox = store
    let folder = profile
    worker = nil
    pageRequest = nil
    activeSend = nil
    store = nil
    profile = nil
    status = reason
    return Task {
      await child?.close()
      await page?.close()
      await sender?.close()
      await inbox?.close()
      if let folder { try? FileManager.default.removeItem(at: folder) }
    }
  }

  func fail(_ ticket: UUID, _ message: String) {
    guard generation == ticket else { return }
    stop(message)
    warning = message
  }

  func bind(_ account: String) throws {
    guard !account.isEmpty, owner.isEmpty || owner == account else {
      throw BridgeError.wrongAccount
    }
    if store == nil { store = try LiveStore(network: id, owner: account) }
    owner = account
    joining = false
    connected = true
    clearChallenge()
    status = "Connected"
  }

  func apply(_ events: [InboxEvent], ticket: UUID, snapshot: Bool = false) async throws {
    try check(ticket)
    guard let store else { throw BridgeError.disconnected }
    let updated = try await store.ingest(events, snapshot: snapshot)
    try check(ticket)
    rooms = updated
    if room == nil {
      selected = updated.first?.id
      messages = []
      draft = ""
    }
    if let selected, events.contains(where: { $0.conversationID == selected }) || messages.isEmpty {
      try await load()
    }
  }

  func load(older: Bool = false) async throws {
    guard let store, let room else { return }
    let marker = UUID()
    lastRead = marker
    let before = older ? messages.first?.cursor : nil
    let rows = try await store.read(room, before: before)
    guard lastRead == marker, selected == room.id, self.store === store else { return }
    more = rows.count == 50
    if older {
      messages.insert(contentsOf: rows.reversed(), at: 0)
    } else {
      messages = Array(rows.reversed())
    }
  }

  func choose(_ key: String) {
    guard key != selected, rooms.contains(where: { $0.id == key }) else { return }
    selected = key
    draft = ""
    messages = []
    more = false
    if sending == nil { delivery = "" }
    Task { try? await load() }
  }

  func makeWorker(pair: Bool = false) throws -> BridgeConnection {
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      throw BridgeError.invalidProfile
    }
    let mode: WorkerPipe.Mode
    if provider.isDevice {
      let folder = try LiveStore.scratch()
      profile = folder
      let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
      mode = .device(profile: folder, key: key, pair: pair)
    } else if provider == .telegram {
      mode = .telegram(script: root.appendingPathComponent("Bridges/Telegram/telegram_worker.py"))
    } else {
      mode = .page
    }
    return try BridgeConnection(provider, executable: executable, mode: mode)
  }

  func start(values: [String: String], file: URL? = nil) {
    guard !joining, !connected else { return }
    warning = nil
    delivery = ""
    status = "Connecting…"
    joining = true
    let ticket = generation
    listener = Task { [self] in
      do {
        try check(ticket)
        switch provider {
        case .iMessage:
          guard let file else { throw BridgeError.invalidProfile }
          let db = try MessagesSnapshot(
            selectedMessagesDatabase: file, account: values["user"] ?? "")
          direct = DirectChannel(
            read: { try await db.receive() },
            send: { [weak self] target, text, _ in
              guard try await db.receive().contains(where: { $0.conversationID == target }),
                let self
              else { throw BridgeError.wrongAccount }
              try self.check(ticket)
              try await MessagesDelivery.send(to: target, text: text)
            })
          try bind(db.ownerID)
          try await refresh(ticket)
          if rooms.isEmpty {
            warning = "No matching iMessage text. Check the login value and Messages permissions."
          }
        case .matrix:
          guard let url = URL(string: values["server"] ?? "") else { throw BridgeError.malformed }
          let reader = try MatrixInbox(
            server: url, user: values["user"] ?? "", accessToken: values["token"] ?? "")
          direct = DirectChannel(
            read: { try await reader.receive() },
            send: { target, text, request in
              try await reader.sendText(text, to: target, transaction: request)
            })
          try bind(reader.ownerID)
          try await refresh(ticket)
        case .instagram, .linkedIn:
          guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw BridgeError.invalidProfile
          }
          web = WebLogin(id)
        case .telegram:
          let child = try makeWorker()
          worker = child
          try await child.write(
            encode([
              "action": "login", "api_id": values["api"] ?? "", "api_hash": values["hash"] ?? "",
            ]))
          try await listen(child, ticket)
        default:
          let child = try makeWorker(pair: true)
          worker = child
          try await listen(child, ticket)
        }
      } catch BridgeError.invalidProfile {
        fail(
          ticket,
          provider == .iMessage
            ? "Choose the Messages database for this Mac."
            : "Missing worker. Run ./scripts/start.sh and check its build report.")
      } catch {
        fail(
          ticket, "Could not connect to \(id). Check sign-in, permissions and worker availability.")
      }
    }
  }
  func encode(_ value: Object) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
  func parse(_ bytes: Data) throws -> Object {
    guard let object = try JSONSerialization.jsonObject(with: bytes) as? Object else {
      throw BridgeError.malformed
    }
    return object
  }
}

@MainActor struct DirectChannel {
  let read: () async throws -> [InboxEvent]
  let send: (String, String, UUID) async throws -> Void
}
