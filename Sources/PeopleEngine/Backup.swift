import CryptoKit
import Foundation

enum Recovery {
  static let header = Data("ohm-people-backup-v1\n".utf8)
  static func generate() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
  }
  static func key(_ token: String) throws -> SymmetricKey {
    guard let data = Data(base64Encoded: token.trimmingCharacters(in: .whitespacesAndNewlines)),
      data.count == 32
    else { throw Problem.invalid }
    return SymmetricKey(data: data)
  }
  static func history(_ state: Ledger) throws -> Data {
    try state.validate()
    var copy = state
    copy.live = nil
    copy.outbox = nil
    for p in copy.sources.keys {
      copy.sources[p]?.location = nil
      copy.sources[p]?.paused = true
      copy.sources[p]?.cursor = 0
      copy.sources[p]?.reconciled = nil
    }
    for k in copy.routes.keys {
      copy.routes[k]?.photo = nil
      copy.routes[k]?.remote = nil
      if let messages = copy.routes[k]?.messages {
        copy.routes[k]?.messages = messages.mapValues { m in
          Item(
            id: m.id, at: m.at, mine: m.mine, text: m.text, remoteID: m.remoteID, sender: m.sender,
            messageType: m.messageType, file: m.file, reply: m.reply, pinned: m.pinned,
            reactions: m.reactions)
        }
      }
    }
    return try JSONEncoder().encode(copy)
  }
  static func export(_ state: Ledger, _ token: String) throws -> Data {
    let payload = try history(state)
    guard let data = try AES.GCM.seal(payload, using: key(token), authenticating: header).combined
    else { throw Problem.invalid }
    return header + data
  }
  static func restore(_ data: Data, _ token: String) throws -> Ledger {
    guard data.starts(with: header) else { throw Problem.invalid }
    let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst(header.count)))
    let bytes = try AES.GCM.open(box, using: key(token), authenticating: header)
    return try decode(bytes)
  }
  static func decode(_ bytes: Data) throws -> Ledger {
    let value = try JSONDecoder().decode(Ledger.self, from: bytes)
    try value.validate()
    guard value.live == nil, value.outbox == nil, value.revision >= 0, value.revision < Int64.max,
      value.sources.values.allSatisfy({
        $0.paused && $0.location == nil && $0.cursor == 0 && $0.reconciled == nil
      }),
      value.routes.values.allSatisfy({ $0.remote == nil && $0.photo == nil })
    else { throw Problem.invalid }
    return value
  }
}
