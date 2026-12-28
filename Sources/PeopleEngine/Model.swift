import CryptoKit
import Foundation

enum Problem: Error {
  case invalid, access, locked, corrupt, wrongOwner, offline, unavailable, busy, tooLarge
}

// Adapter namespaces are data only. A name cannot start a process or load a plugin.
func validNetwork(_ name: String) -> Bool {
  (1...64).contains(name.utf8.count)
    && name.utf8.allSatisfy {
      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        || [32, 45, 46, 95].contains($0)
    } && name == name.trimmingCharacters(in: .whitespaces)
}
private let hexDigits = Array("0123456789abcdef".utf8)
func digestBytes(_ data: Data) -> String {
  var result = [UInt8]()
  result.reserveCapacity(64)
  for byte in SHA256.hash(data: data) {
    result.append(hexDigits[Int(byte >> 4)])
    result.append(hexDigits[Int(byte & 15)])
  }
  return String(decoding: result, as: UTF8.self)
}
func digest(_ parts: String...) -> String {
  digestBytes(try! JSONEncoder().encode(parts))
}
struct Item: Codable, Hashable, Sendable {
  var id: String
  var at: Int64
  var mine: Bool
  var text: String
  var preserveLive: Bool?
  var remoteID: String?
  var sender: String?
  var messageType: Int32?
  var file: SharedFile?
  var reply: String?
  var pinned: Bool?
  var reactions: [MessageReaction]?
}
struct ChatRow: Codable, Sendable {
  var id: String
  var name: String
  var photo: String?
  var messages: [Item]
}
struct Batch: Codable, Sendable {
  var owner: String
  var chats: [ChatRow]
  var cursor: Int64 = 0
  var complete = true
  var more = false
  var accounts: [String]?
}
struct MessageReaction: Codable, Hashable, Sendable {
  let emoji: String
  var count: Int
  var chosen: Bool?
}
struct SharedFile: Codable, Hashable, Sendable {
  let name: String
  let mime: String
  let size: Int
  let voice: Bool?
  var visual: Bool { mime.hasPrefix("image/") || mime.hasPrefix("video/") }
}
