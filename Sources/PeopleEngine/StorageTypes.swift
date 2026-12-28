import Foundation

// Internal v3 schema types. The developer protocol does not expose credentials or sends.
struct Checkpoint: Codable, Sendable {
  var stamp = ""
  var checked: Int64 = 0
  var photoAt: Int64 = 0
  var older = ""
  var historyAt: Int64 = 0
  var startReached = false
  var anchor: Int64 = 0
  var catchup: Catch?
  struct Catch: Codable, Sendable {
    var cursor: String
    var until: Int64
  }
}

struct Credentials: Codable, Sendable {
  var id = UUID()
  var remote = ""
  var session = Data()
  var checkpoints = [String: Checkpoint]()
  var after = [String: String]()
  var aliases = [String: String]()
  var titles = [String: String]()
  var blocked = Set<String>()
  var deleted = [String: Set<String>]()
  var retryAfter: Date?
}
struct RemoteDialog: Codable, Sendable, Equatable {
  var target: String
  var readOnly = false
  var room: String?
  var username: String?
  var members: [String: String]?
  var peer: String?
  var info: Info?
  struct Info: Codable, Sendable, Equatable {
    var room: String?
    var unread: Int?
    var archived: Bool?
    var pinned: Bool?
    var readMax: Int?
    var participants: Int?
    var draft: String?
  }
}

struct PendingSend: Codable, Sendable, Identifiable {
  enum Phase: String, Codable, Sendable {
    case queued, sending, uncertain, failed
  }
  var id = UUID()
  let owner: String
  let route: String
  let target: String
  var session: UUID
  let text: String
  let reply: String?
  var randomID = Int64.random(in: 1...Int64.max)
  var created = Date()
  var phase = Phase.queued
  var retryAfter: Date?
  var key: String { digest("queued", id.uuidString) }
}
