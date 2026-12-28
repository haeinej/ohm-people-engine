import Darwin
import Foundation

/// A single blocking worker session. Drive this from a dedicated serial queue, never the UI thread.
/// The host is responsible for trusting the worker files and for protecting every returned frame.
public final class WorkerPipe {
  public let provider: BridgeProvider
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()
  private var pending = Data()
  private let maxFrame = 16 * 1024 * 1024

  public enum Mode {
    case page
    case telegram(script: URL)
    case device(profile: URL, key: Data, pair: Bool)
  }

  /// Supply the actual executable URL, or a trusted virtual environment's Python for Telegram.
  public init(_ provider: BridgeProvider, executable: URL, mode: Mode) throws {
    self.provider = provider
    guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
      throw BridgeError.invalidProfile
    }
    var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
    var bytes: Data?
    switch mode {
    case .page:
      guard provider == .instagram || provider == .linkedIn else { throw BridgeError.unsupported }
      process.arguments = provider == .instagram ? ["sync"] : []
    case .telegram(let script):
      guard provider == .telegram, script.isFileURL,
        script.lastPathComponent == "telegram_worker.py"
      else { throw BridgeError.unsupported }
      process.arguments = ["-E", "-s", "-B", script.path]
    case .device(let profile, let key, let pair):
      guard provider.isDevice, key.count == 32 else { throw BridgeError.unsupported }
      try Self.check(profile, provider, pair)
      environment["PEOPLE_PROFILE"] = profile.path
      environment["PEOPLE_PAIR"] = pair ? "1" : "0"
      if let id = provider.embeddedID {
        process.arguments = ["--device", id]
      } else if provider == .whatsApp {
        process.arguments = ["--orbit"]
      } else {
        process.arguments = [
          profile.appendingPathComponent("device.enc").path, pair ? "pair" : "resume",
        ]
      }
      bytes = provider == .kakaoTalk ? key : key.base64EncodedData() + Data([10])
    }
    process.executableURL = executable
    process.environment = environment
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
      throw BridgeError.disconnected
    }
    do {
      try process.run()
      if let bytes { try input.fileHandleForWriting.write(contentsOf: bytes) }
    } catch {
      close()
      throw BridgeError.disconnected
    }
  }

  private static func check(_ url: URL, _ provider: BridgeProvider, _ pair: Bool) throws {
    var info = stat()
    guard url.isFileURL, url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
      lstat(url.path, &info) == 0, info.st_uid == getuid(),
      info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700
    else { throw BridgeError.invalidProfile }
    let marker = url.appendingPathComponent("people-device-" + provider.rawValue)
    if pair {
      guard try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
        throw BridgeError.invalidProfile
      }
      let fd = Darwin.open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw BridgeError.invalidProfile }
      Darwin.close(fd)
    } else {
      guard lstat(marker.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == getuid(), info.st_mode & 0o077 == 0
      else { throw BridgeError.invalidProfile }
    }
  }

  /// Authorize or read only. The raw worker protocols may support additional operations.
  public func write(_ object: [String: Any]) throws {
    let keys = Set(object.keys)
    if provider.isDevice {
      let kind = object["kind"] as? String ?? ""
      guard ["input", "metaWeb", "xWeb", "resume"].contains(kind),
        keys.isSubset(of: ["kind", "input", "after"])
      else { throw BridgeError.unsupported }
    } else if provider == .telegram {
      let action = object["action"] as? String
      guard keys == ["password"] || ["sync", "login", "probe"].contains(action ?? ""),
        keys.isSubset(of: [
          "action", "api_id", "api_hash", "owner", "password", "session", "known", "refreshBefore",
        ])
      else { throw BridgeError.unsupported }
    } else {
      guard keys.isSubset(of: ["session", "login", "known", "refreshBefore"]) else {
        throw BridgeError.unsupported
      }
    }
    guard JSONSerialization.isValidJSONObject(object) else { throw BridgeError.malformed }
    let data = try JSONSerialization.data(withJSONObject: object)
    guard data.count <= 1024 * 1024 else { throw BridgeError.tooLarge }
    do { try input.fileHandleForWriting.write(contentsOf: data + Data([10])) } catch {
      close()
      throw BridgeError.disconnected
    }
  }

  /// The raw reply can include a QR challenge or a refreshed session. Never log it.
  public func read(timeout: TimeInterval = 90) throws -> Data {
    guard timeout.isFinite, (0...600).contains(timeout) else { throw BridgeError.malformed }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    let fd = output.fileHandleForReading.fileDescriptor
    var bytes = [UInt8](repeating: 0, count: 65536)
    while true {
      if let end = pending.firstIndex(of: 10) {
        let frame = Data(pending[..<end])
        pending.removeSubrange(...end)
        guard frame.count <= maxFrame else {
          close()
          throw BridgeError.tooLarge
        }
        return frame
      }
      if pending.count > maxFrame {
        close()
        throw BridgeError.tooLarge
      }
      if ProcessInfo.processInfo.systemUptime >= deadline {
        close()
        throw BridgeError.disconnected
      }
      var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
      let result = poll(&p, 1, 250)
      if result == 0 || (result < 0 && errno == EINTR) { continue }
      guard result > 0 else {
        close()
        throw BridgeError.disconnected
      }
      let count = Darwin.read(fd, &bytes, bytes.count)
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else {
        close()
        throw BridgeError.disconnected
      }
      pending.append(contentsOf: bytes.prefix(count))
    }
  }

  public func close() {
    try? input.fileHandleForWriting.close()
    try? output.fileHandleForReading.close()
    if process.isRunning { process.terminate() }
  }
  deinit { close() }
}
