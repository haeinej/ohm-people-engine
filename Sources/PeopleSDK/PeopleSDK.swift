import Darwin
import Foundation

/// Wire types shared by the developer service and Swift clients. All times are Unix milliseconds.
public enum PeopleAPI {
  public static let version = 1
  public enum Failure: String, Error, Codable, Sendable {
    case badRequest, unsupported, denied, unavailable, tooLarge, disconnected
  }
  public struct Conversation: Codable, Sendable {
    public init(route: String, network: String, name: String, person: UUID, chat: UUID) {
      self.route = route
      self.network = network
      self.name = name
      self.person = person
      self.chat = chat
    }
    public let route: String
    public let network: String
    public let name: String
    public let person: UUID
    public let chat: UUID
  }
  public struct Cursor: Codable, Sendable, Equatable {
    public init(at: Int64, id: String) {
      self.at = at
      self.id = id
    }
    public let at: Int64
    public let id: String
  }
  public struct Message: Codable, Sendable {
    public init(cursor: Cursor, route: String, mine: Bool, text: String, reply: String?) {
      self.cursor = cursor
      self.route = route
      self.mine = mine
      self.text = text
      self.reply = reply
    }
    public let cursor: Cursor
    public let route: String
    public let mine: Bool
    public let text: String
    public let reply: String?
  }
  public enum Scope: Codable, Sendable { case conversation(UUID), person(UUID) }
  public enum Query: Codable, Sendable {
    case conversations
    /// Append an event to a developer workspace. Never contacts the provider.
    case ingest(
      network: String, owner: String, conversation: String, name: String,
      message: String, at: Int64, mine: Bool, text: String, group: Bool? = nil)
    case messages(route: String, before: Cursor? = nil, limit: Int = 50, search: String? = nil)
    case link(first: UUID, second: UUID, identity: Bool, chat: Bool)
    case unlink(id: UUID, identity: Bool)
    case allow(agent: String, scope: Scope, from: Int64, to: Int64, expires: Int64)
    case revoke(token: UUID)
    case agentPage(
      agent: String, token: UUID, route: String, before: Cursor?, limit: Int, search: String?)
  }
  public struct Request: Codable, Sendable {
    public let version: Int
    public let id: UUID
    public let query: Query
    public init(_ query: Query) {
      self.query = query
      version = PeopleAPI.version
      id = UUID()
    }
  }
  public enum Result: Codable, Sendable {
    case conversations([Conversation])
    case messages([Message])
    case saved(revision: Int64)
    case allowed(token: UUID, routes: [String])
    case revoked
    case failure(Failure)
  }
  public struct Response: Codable, Sendable {
    public init(version: Int, id: UUID?, result: Result) {
      self.version = version
      self.id = id
      self.result = result
    }
    public let version: Int
    public let id: UUID?
    public let result: Result
  }
}

/// One trusted host per private pipe. Never hand the owner transport to an agent.
public actor PeopleClient {
  private let process: Process
  private let reader: FileHandle
  private let writer: FileHandle
  public enum Source: Sendable {
    case fixture
    case history(file: URL, recoveryKey: String)
    case workspace(directory: URL, key: Data, seedFixture: Bool = false)
  }

  public init(executable: URL, source: Source) throws {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    var secret: Data?
    process.executableURL = executable
    switch source {
    case .fixture:
      process.arguments = ["--fixture"]
    case .history(let file, let recoveryKey):
      guard file.isFileURL, let bytes = Data(base64Encoded: recoveryKey), bytes.count == 32
      else { throw PeopleAPI.Failure.badRequest }
      secret = bytes
      process.arguments = ["--history", file.path]
    case .workspace(let directory, let key, let seedFixture):
      guard directory.isFileURL, key.count == 32 else { throw PeopleAPI.Failure.badRequest }
      secret = key
      process.arguments = [seedFixture ? "--seed" : "--workspace", directory.path]
    }
    process.standardInput = input
    process.standardOutput = output
    self.process = process
    reader = output.fileHandleForReading
    writer = input.fileHandleForWriting
    guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
      throw PeopleAPI.Failure.unavailable
    }
    try process.run()
    if let secret {
      try writer.write(contentsOf: secret)
    }
  }
  /// Call only after obtaining the user's approval of the exact scope and dates.
  public func allow(
    agent: String, scope: PeopleAPI.Scope, timestamps: Range<Int64>,
    until: Date
  ) throws -> PeopleAgentReader {
    let expiry = until.timeIntervalSince1970 * 1000
    guard expiry.isFinite, expiry > 0, expiry < Double(Int64.max) else {
      throw PeopleAPI.Failure.badRequest
    }
    guard
      case .allowed(let token, let routes) = try request(
        .allow(
          agent: agent, scope: scope,
          from: timestamps.lowerBound, to: timestamps.upperBound, expires: Int64(expiry)))
    else { throw PeopleAPI.Failure.denied }
    return PeopleAgentReader(client: self, agent: agent, token: token, routes: routes)
  }
  public func revoke(_ reader: PeopleAgentReader) throws {
    _ = try request(.revoke(token: reader.token))
  }
  public func close() {
    try? writer.close()
    try? reader.close()
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
  }
  public func request(_ query: PeopleAPI.Query) throws -> PeopleAPI.Result {
    let request = PeopleAPI.Request(query)
    let bytes = try JSONEncoder().encode(request)
    guard bytes.count <= 4096 else { throw PeopleAPI.Failure.tooLarge }
    guard process.isRunning else { throw PeopleAPI.Failure.disconnected }
    let response: PeopleAPI.Response
    do {
      try writer.write(contentsOf: bytes + Data([10]))
      var received = Data()
      let deadline = ContinuousClock.now.advanced(by: .seconds(60))
      while received.last != 10 {
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard ContinuousClock.now < deadline else { throw PeopleAPI.Failure.unavailable }
        let status = poll(&fd, 1, 500)
        if status == 0 || (status < 0 && errno == EINTR) { continue }
        guard status > 0 else { throw PeopleAPI.Failure.disconnected }
        var chunk = [UInt8](repeating: 0, count: 65536)
        let size = Darwin.read(reader.fileDescriptor, &chunk, chunk.count)
        if size < 0 && errno == EINTR { continue }
        guard size > 0 else { throw PeopleAPI.Failure.disconnected }
        received.append(contentsOf: chunk.prefix(size))
        guard received.count <= 16_777_216 else { throw PeopleAPI.Failure.tooLarge }
      }
      response = try JSONDecoder().decode(PeopleAPI.Response.self, from: received)
      guard response.id == request.id, response.version == PeopleAPI.version else {
        throw PeopleAPI.Failure.unsupported
      }
    } catch {
      close()
      throw error
    }
    if case .failure(let failure) = response.result { throw failure }
    return response.result
  }
}

/// Only this interface is for the agent adapter. The host retains the owner client.
public struct PeopleAgentReader: Sendable {
  fileprivate let client: PeopleClient
  fileprivate let agent: String
  fileprivate let token: UUID
  public let routes: [String]

  public func messages(
    route: String, before: PeopleAPI.Cursor? = nil, limit: Int = 50,
    search: String? = nil
  ) async throws -> [PeopleAPI.Message] {
    guard
      case .messages(let rows) = try await client.request(
        .agentPage(
          agent: agent, token: token,
          route: route, before: before, limit: limit, search: search))
    else { throw PeopleAPI.Failure.denied }
    return rows
  }
}
