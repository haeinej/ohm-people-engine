import Foundation
import SQLite3
import XCTest

@testable import PeopleBridges

final class BridgeTests: XCTestCase {
  func testPageAccountAndRenewedSession() throws {
    let owner = "sample"
    let data = Data(
      #"{"owner":"sample","complete":true,"session":{"owner":"other"},"chats":[]}"#.utf8)
    for provider: BridgeProvider in [.telegram, .linkedIn, .instagram] {
      XCTAssertThrowsError(try BridgeBatch.page(provider, ownerID: owner, data: data))
      XCTAssertThrowsError(try BridgeBatch.page(provider, ownerID: "other", data: data))
    }
    XCTAssertThrowsError(try BridgeBatch.page(.signal, ownerID: owner, data: data))
  }

  func testDeviceIdentityAndPrivacy() throws {
    let devices = BridgeProvider.allCases.filter(\.isDevice)
    XCTAssertEqual(devices.count, 10)
    XCTAssertEqual(Set(devices.compactMap(\.embeddedID)).count, 8)
    for provider in devices {
      let hello = Data(#"{"kind":"identity","account":"sample"}"#.utf8)
      let chat = Data(#"{"kind":"chat","chat":{"ID":"c","Messages":[]}}"#.utf8)
      var stream = try DeviceStream(provider, ownerID: "sample")
      XCTAssertThrowsError(try stream.accept(chat))
      XCTAssertThrowsError(try stream.accept(hello))
      stream = try DeviceStream(provider, ownerID: "sample")
      try XCTAssertNil(stream.accept(hello))
      XCTAssertThrowsError(try stream.accept(Data(#"{"kind":"identity","account":"other"}"#.utf8)))
      XCTAssertFalse(stream.authenticated)
      for detail in [
        #""Locked":true"#, #""Timer":10"#, #""Clear":true"#,
        #""Messages":[{"ID":"x","Body":"hidden","Time":1,"Mine":true,"Delete":true}]"#,
      ] {
        stream = try DeviceStream(provider, ownerID: "sample")
        try XCTAssertNil(stream.accept(hello))
        let payload = #"{"kind":"chat","chat":{"ID":"c",\#(detail)}}"#
        XCTAssertThrowsError(try stream.accept(Data(payload.utf8))) {
          XCTAssertEqual($0 as? BridgeError, .reconciliationRequired)
        }
      }
    }
  }

  func testMatrixPlaintextAndEncryption() throws {
    let url = try XCTUnwrap(URL(string: "https://matrix.example.org"))
    let account = "@sample:example.org"
    let client = try MatrixInbox(server: url, user: account, accessToken: UUID().uuidString)
    XCTAssertThrowsError(
      try MatrixInbox(
        server: URL(string: "http://example.org")!,
        user: account, accessToken: UUID().uuidString))
    let msg =
      #"{"type":"m.room.message","event_id":"1","sender":"@sample:example.org","origin_server_ts":42,"content":{"body":"ok"}}"#
    let sync =
      #"{"rooms":{"join":{"a":{"state":{"events":[]},"timeline":{"events":[\#(msg)]}},"b":{"state":{"events":[{"type":"m.room.encryption"}]},"timeline":{"events":[\#(msg)]}}}}}"#
    let events = try client.decode(Data(sync.utf8))
    XCTAssertEqual(events.map(\.conversationID), ["a"])
    XCTAssertTrue(events[0].mine && events[0].isGroup)
  }

  func testSnapshotBoundsAndAccounts() throws {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
    let sql = """
      CREATE TABLE chat (guid,display_name,chat_identifier,account_login);
      CREATE TABLE message (guid,date,is_from_me,text,service,associated_message_type,item_type,date_retracted);
      CREATE TABLE chat_message_join (message_id,chat_id);
      INSERT INTO chat VALUES ('iMessage;-;1','Sam','1','demo'),('iMessage;+;2','Team','2','other');
      INSERT INTO message VALUES ('1',1000000,0,'old','iMessage',0,0,0),('2',2000000,1,'new','iMessage',0,0,0),
        ('3',3000000,0,'other','iMessage',0,0,0),('4',4000000,0,'removed','iMessage',0,0,1),
        ('5',5000000,0,'sms','SMS',0,0,0);
      INSERT INTO chat_message_join VALUES (1,1),(2,1),(3,2),(4,1),(5,1);
      """
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
    let snapshot = try Data(contentsOf: url)
    let page = try MessagesSnapshot(file: url, account: "demo", limit: 1).page()
    XCTAssertEqual(page.events.map(\.text), ["new"])
    XCTAssertEqual(page.events.first?.timestamp, 978_307_200_002)
    let older = try MessagesSnapshot(
      file: url, account: "demo", beforeRowID: XCTUnwrap(page.lastRowID)
    ).page()
    XCTAssertEqual(older.events.map(\.text), ["old"])
    XCTAssertEqual(try Data(contentsOf: url), snapshot)
  }

  func testPipeUsesOnlyReadCommands() throws {
    let executable = URL(fileURLWithPath: "/bin/cat")
    let pipe = try WorkerPipe(.linkedIn, executable: executable, mode: .page)
    defer { pipe.close() }
    XCTAssertThrowsError(try pipe.write(["send": ["text": "deny"]]))
    try pipe.write(["known": [String: String]()])
    XCTAssertEqual(String(decoding: try pipe.read(timeout: 2), as: UTF8.self), #"{"known":{}}"#)
    let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = Data(repeating: 1, count: 32)
    XCTAssertThrowsError(
      try WorkerPipe(
        .signal, executable: executable, mode: .device(profile: folder, key: key, pair: false)))
    try Data().write(to: folder.appendingPathComponent("unrelated"))
    XCTAssertThrowsError(
      try WorkerPipe(
        .signal, executable: executable, mode: .device(profile: folder, key: key, pair: true)))
  }
}

#if DEBUG
  final class MatrixDispatchTests: XCTestCase {
    @MainActor func testSendRechecksJoinedPlaintextRoom() async throws {
      let origin = try XCTUnwrap(URL(string: "https://matrix.example.org"))
      let txn = UUID()
      var client = try MatrixInbox(
        server: origin, user: "@sample:example.org", accessToken: UUID().uuidString)
      client.testResponse = { request in
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.host, origin.host)
        if url.path.hasSuffix("/whoami") { return Data(#"{"user_id":"@sample:example.org"}"#.utf8) }
        if url.path.hasSuffix("/sync") {
          let item =
            #"{"type":"m.room.message","event_id":"a","sender":"@sample:example.org","origin_server_ts":5,"content":{"body":"local"}}"#
          return Data(
            #"{"rooms":{"join":{"!open:example.org":{"state":{"events":[]},"timeline":{"events":[\#(item)]}},"!sealed:example.org":{"state":{"events":[{"type":"m.room.encryption"}]},"timeline":{"events":[\#(item)]}}}}}"#
              .utf8)
        }
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(
          url.path,
          "/_matrix/client/v3/rooms/!open:example.org/send/m.room.message/" + txn.uuidString)
        let body =
          try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
        XCTAssertEqual(body, ["msgtype": "m.text", "body": "test"])
        return Data(#"{"event_id":"confirmed"}"#.utf8)
      }
      try await client.sendText("test", to: "!open:example.org", transaction: txn)
      for room in ["!sealed:example.org", "!other:example.org"] {
        do {
          try await client.sendText("test", to: room, transaction: txn)
          XCTFail("Unexpected send")
        } catch BridgeError.authorization {}
      }
    }
  }
#endif
