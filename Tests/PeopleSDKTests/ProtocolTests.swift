import Foundation
import PeopleSDK
import XCTest

final class ProtocolTests: XCTestCase {
  func testMessageCursorSurvivesRoundTrip() throws {
    let cursor = PeopleAPI.Cursor(at: 42, id: "event-01")
    let request = PeopleAPI.Request(
      .messages(route: "room", before: cursor, limit: 10, search: "hello"))
    let result = try JSONDecoder().decode(
      PeopleAPI.Request.self, from: JSONEncoder().encode(request))
    XCTAssertEqual(request.id, result.id)
    XCTAssertEqual(result.version, 1)
    guard case .messages(let route, let before, let limit, let search) = result.query else {
      return XCTFail()
    }
    XCTAssertEqual(route, "room")
    XCTAssertEqual(before, cursor)
    XCTAssertEqual(limit, 10)
    XCTAssertEqual(search, "hello")
  }
}
