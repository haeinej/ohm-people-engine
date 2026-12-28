import CryptoKit
import Foundation
import PeopleBridges
import PeopleSDK

extension Smoke {
  static func testBridges(_ executable: URL) async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
      UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }
    let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    let source = PeopleClient.Source.workspace(directory: folder, key: key)
    let client = try PeopleClient(executable: executable, source: source)
    let page = Data(
      #"{"owner":"sample","complete":true,"chats":[{"id":"c","title":"Sam","group":false,"messages":[{"id":"1","at":42000,"mine":false,"text":"local"}]}]}"#
        .utf8)
    let identity = Data(#"{"kind":"identity","account":"sample"}"#.utf8)
    let chat = Data(
      #"{"kind":"chat","chat":{"ID":"c","Title":"Room","Group":true,"Messages":[{"ID":"1","Time":42,"Mine":false,"Body":"local"}]}}"#
        .utf8)
    for provider in BridgeProvider.allCases where provider != .matrix && provider != .iMessage {
      let batch: BridgeBatch
      if provider.isDevice {
        var stream = try DeviceStream(provider, ownerID: "sample")
        _ = try stream.accept(identity)
        guard let rows = try stream.accept(chat) else { throw BridgeError.malformed }
        batch = rows
      } else {
        batch = try .page(provider, ownerID: "sample", data: page)
      }
      for _ in 0..<2 { try await client.sync(from: batch) }
    }
    await client.close()
    let reopened = try PeopleClient(executable: executable, source: source)
    let rooms = try await reopened.conversations()
    guard Set(rooms.map(\.network)).count == 13, rooms.count == 13 else {
      throw BridgeError.malformed
    }
    for room in rooms {
      let rows = try await reopened.messages(in: room.route)
      guard rows.count == 1, rows[0].cursor.at == 42000 else { throw BridgeError.malformed }
      if BridgeProvider(rawValue: room.network)?.isDevice == true {
        do {
          _ = try await reopened.allow(
            agent: "reader", scope: .person(room.person), timestamps: 0..<50000,
            until: Date().addingTimeInterval(30))
          throw BridgeError.malformed
        } catch PeopleAPI.Failure.denied {}
      }
    }
    await reopened.close()
    print(
      "13 worker adapters → SDK → engine: account isolation, replay, group scopes and restart OK")
  }
}
