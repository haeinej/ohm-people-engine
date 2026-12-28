import AppKit
import PeopleBridges

// The script is constant. Target and message are Apple event parameters, never script source.
enum MessagesDelivery {
  static let script = """
    on deliver(chatID, bodyText)
      tell application "Messages"
        set targetChat to chat id chatID
        if (id of targetChat) is not chatID then error "Chat unavailable"
        if (service type of account of targetChat) is not iMessage then error "Not iMessage"
        send bodyText to targetChat
      end tell
      return true
    end deliver
    """
  static func send(to target: String, text: String) async throws {
    guard target.lowercased().hasPrefix("imessage;"), !text.isEmpty else {
      throw BridgeError.malformed
    }
    try await MainActor.run {
      guard let program = NSAppleScript(source: script) else { throw BridgeError.disconnected }
      let event = NSAppleEventDescriptor(
        eventClass: 0x6173_6372, eventID: 0x7073_6272, targetDescriptor: nil, returnID: -1,
        transactionID: 0)
      event.setParam(NSAppleEventDescriptor(string: "deliver"), forKeyword: 0x736e_616d)
      let values = NSAppleEventDescriptor.list()
      values.insert(NSAppleEventDescriptor(string: target), at: 1)
      values.insert(NSAppleEventDescriptor(string: text), at: 2)
      event.setParam(values, forKeyword: 0x2d2d_2d2d)
      var error: NSDictionary?
      let reply = program.executeAppleEvent(event, error: &error)
      guard error == nil, reply.booleanValue else { throw BridgeError.disconnected }
    }
  }
}
