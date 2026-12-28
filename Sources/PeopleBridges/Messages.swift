import Foundation
import PeopleSDK
import SQLite3

/// An explicitly supplied, consistent SQLite snapshot. No discovery or system database fallback.
public struct MessagesSnapshot: PeopleConnector {
  public let network = BridgeProvider.iMessage.rawValue
  public let ownerID: String
  private let file: URL
  private let live: Bool
  private let before: Int64
  private let limit: Int32

  public init(file: URL, account: String, beforeRowID: Int64 = .max, limit: Int = 100) throws {
    guard file.isFileURL, !account.isEmpty, beforeRowID > 0, (1...200).contains(limit),
      !account.utf8.contains(0),
      file.standardizedFileURL.path == file.resolvingSymlinksInPath().path,
      !file.path.contains("/Library/Messages/"),
      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else { throw BridgeError.invalidProfile }
    self.live = false
    self.file = file
    ownerID = account
    before = beforeRowID
    self.limit = Int32(limit)
  }

  /// Never called by the demo or test mode. Only accept an explicit user selection.
  public init(selectedMessagesDatabase file: URL, account: String) throws {
    guard file.isFileURL, !account.isEmpty, !account.utf8.contains(0),
      file.standardizedFileURL.path == file.resolvingSymlinksInPath().path,
      file.path
        == FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Messages/chat.db").resolvingSymlinksInPath().path
    else { throw BridgeError.invalidProfile }
    self.file = file
    live = true
    ownerID = account
    before = .max
    limit = 200
  }

  public func receive() async throws -> [InboxEvent] { try page().events }

  /// Pass the last returned row ID to a new snapshot reader to fetch older text.
  public func page() throws -> (events: [InboxEvent], lastRowID: Int64?) {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard
      sqlite3_open_v2(
        live ? file.absoluteString + "?mode=ro" : file.absoluteString + "?immutable=1", &db,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
    else { throw BridgeError.invalidProfile }
    let sql = """
      SELECT m.ROWID,c.guid,COALESCE(NULLIF(c.display_name,''),c.chat_identifier,c.guid),
        m.guid,m.date,m.is_from_me,m.text
      FROM message m JOIN chat_message_join j ON j.message_id=m.ROWID
      JOIN chat c ON c.ROWID=j.chat_id
      WHERE c.account_login=? AND m.service='iMessage' AND m.ROWID<?
        AND m.text IS NOT NULL AND length(m.text)>0 AND m.associated_message_type=0
        AND m.item_type=0 AND COALESCE(m.date_retracted,0)=0
        AND (c.guid LIKE 'iMessage;-;%' OR c.guid LIKE 'iMessage;+;%')
      ORDER BY m.ROWID DESC LIMIT ?
      """
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
      sqlite3_bind_text(
        statement, 1, ownerID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        == SQLITE_OK,
      sqlite3_bind_int64(statement, 2, before) == SQLITE_OK,
      sqlite3_bind_int(statement, 3, limit) == SQLITE_OK
    else { throw BridgeError.unsupported }
    func value(_ i: Int32) throws -> String {
      guard let text = sqlite3_column_text(statement, i) else { throw BridgeError.malformed }
      return String(cString: text)
    }
    var events = [InboxEvent]()
    var last: Int64?
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { return (events, last) }
      guard status == SQLITE_ROW else { throw BridgeError.malformed }
      let room = try value(1)
      let seconds = sqlite3_column_int64(statement, 4) / 1_000_000
      let time = seconds + 978_307_200_000
      last = sqlite3_column_int64(statement, 0)
      events.append(
        .init(
          conversationID: room, displayName: try value(2), messageID: try value(3),
          timestamp: time, mine: sqlite3_column_int(statement, 5) != 0, text: try value(6),
          isGroup: room.lowercased().hasPrefix("imessage;+;")))
    }
  }
}
