import Foundation
import PeopleBridges
import PeopleSDK

extension LiveAccount {
  func listen(_ pipe: BridgeConnection, _ ticket: UUID) async throws {
    while true {
      let bytes = try await pipe.next(timeout: connected ? 86400 : 300)
      try check(ticket)
      let obj = try parse(bytes)
      if provider == .telegram {
        switch obj["state"] as? String {
        case "qr":
          qrText = obj["url"] as? String
          status = "Scan in Telegram → Devices"
        case "password":
          qrText = nil
          passwordRequired = true
          status = "Enter your two-step verification password."
        case "saved":
          guard let auth = obj["session"] as? Object, let account = auth["owner"] as? String,
            obj["owner"] as? String == account
          else { throw BridgeError.wrongAccount }
          session = try encode(auth)
          worker = nil
          await pipe.close()
          try check(ticket)
          try bind(account)
          try await refresh(ticket)
          return
        default: throw BridgeError.authorization
        }
      } else {
        try await deviceFrame(bytes, ticket)
      }
    }
  }

  func deviceFrame(_ bytes: Data, _ ticket: UUID) async throws {
    try check(ticket)
    let obj = try parse(bytes)
    let kind = obj["kind"] as? String ?? ""
    if connected, ["input", "display", "qr", "code", "metaWeb", "xWeb"].contains(kind) {
      throw BridgeError.authorization
    }
    if let account = obj["account"] as? String, !owner.isEmpty, account != owner {
      throw BridgeError.wrongAccount
    }
    switch kind {
    case "qr":
      guard let raw = obj["qr"] as? String, raw.count < 1_000_000,
        let image = Data(base64Encoded: raw)
      else { throw BridgeError.malformed }
      qr = image
      code = nil
      status = "Scan in the official \(id) app"
    case "code":
      code = obj["code"] as? String
      qr = nil
      status = "Confirm on your phone"
    case "display":
      clearChallenge()
      if obj["hint"] as? String == "qr" {
        qrText = obj["display"] as? String
        status = "Scan in the official \(id) app"
      } else {
        code = obj["display"] as? String
        status = "Approve the request on your device"
      }
    case "input":
      let rows = try JSONDecoder().decode(
        [ChallengeField].self, from: JSONSerialization.data(withJSONObject: obj["fields"] ?? []))
      guard !rows.isEmpty, rows.count <= 12, Set(rows.map(\.id)).count == rows.count else {
        throw BridgeError.malformed
      }
      clearChallenge()
      fields = rows
      for row in rows { fieldValues[row.id] = row.initial }
      status = String((obj["hint"] as? String ?? "Sign in").prefix(200))
    case "metaWeb":
      guard provider == .messenger, let domain = obj["hint"] as? String,
        ["facebook.com", "messenger.com"].contains(domain)
      else { throw BridgeError.authorization }
      clearChallenge()
      web = WebLogin(domain)
    case "xWeb":
      guard provider == .x else { throw BridgeError.authorization }
      clearChallenge()
      web = WebLogin("X")
    case "identity":
      guard !connected, let account = obj["account"] as? String else {
        throw BridgeError.wrongAccount
      }
      var parser = try DeviceStream(provider, ownerID: account)
      _ = try parser.accept(bytes)
      stream = parser
      try bind(account)
      if provider == .kakaoTalk {
        try await worker?.write(encode(["kind": "resume", "after": [String: String]()]))
      }
      let buffered = pendingFrames
      pendingFrames = []
      for frame in buffered { try await deviceFrame(frame, ticket) }
    case "chat":
      guard connected else {
        guard pendingFrames.count < 256,
          pendingFrames.reduce(bytes.count, { $0 + $1.count }) <= 16 * 1024 * 1024
        else { throw BridgeError.tooLarge }
        pendingFrames.append(bytes)
        return
      }
      guard var parser = stream, let chat = obj["chat"] as? Object, let key = chat["ID"] as? String
      else { throw BridgeError.malformed }
      do {
        if let batch = try parser.accept(bytes) {
          stream = parser
          try await apply(batch.receive(), ticket: ticket)
        }
      } catch BridgeError.reconciliationRequired {
        // Only the affected chat is quarantined. Keep the authenticated parser for other rooms.
        blocked.insert(key)
        await store?.hide(key)
        try await apply([], ticket: ticket)
      }
    case "sent", "rejected", "uncertain":
      guard let request = obj["request"] as? String, let sending, request == sending.uuidString
      else { return }
      finish(sending, kind)
    case "offline":
      status = "Offline"
      warning = "Waiting for the worker to reconnect."
    case "online":
      status = "Connected"
      warning = nil
    case "failed", "busy", "cache_error", "storage_error", "unlinked", "expired", "login",
      "loginFailed", "xLoginFailed", "unsupported":
      throw BridgeError.authorization
    default: break
    }
  }

  func submit(_ input: [String: String]) {
    guard joining, let worker else { return }
    let ticket = generation
    let request: Object
    if passwordRequired {
      request = ["password": input["password"] ?? ""]
    } else {
      request = ["kind": "input", "input": input]
    }
    clearChallenge()
    status = "Verifying…"
    Task {
      do {
        try check(ticket)
        try await worker.write(encode(request))
      } catch { fail(ticket, "Could not submit sign-in. Start again.") }
    }
  }

  func finishWeb() async {
    let ticket = generation
    guard let page = web, joining else { return }
    guard let values = await page.verifiedSession(), generation == ticket, web === page else {
      if generation == ticket { warning = "Finish signing in on the provider page first." }
      return
    }
    web = nil
    warning = nil
    status = "Verifying…"
    do {
      if provider.isDevice {
        guard let worker else { throw BridgeError.disconnected }
        try await worker.write(
          encode(["kind": provider == .x ? "xWeb" : "metaWeb", "input": values]))
      } else {
        try await webSession(values, ticket)
      }
    } catch { fail(ticket, "Could not verify this account. No messages were sent.") }
  }

  func webSession(_ values: [String: String], _ ticket: UUID) async throws {
    let account: String
    if provider == .linkedIn {
      let reply = try await pageCall(["login": values], ticket)
      guard let auth = try parse(reply)["session"] as? Object, let remote = auth["owner"] as? String
      else { throw BridgeError.authorization }
      account = remote
      session = try encode(auth)
    } else {
      guard provider == .instagram, let remote = values["ds_user_id"] else {
        throw BridgeError.authorization
      }
      account = remote
      session = try encode(values)
    }
    try check(ticket)
    try bind(account)
    try await refresh(ticket)
  }

  func pageCall(_ request: Object, _ ticket: UUID) async throws -> Data {
    try check(ticket)
    let child = try makeWorker()
    pageRequest = child
    defer {
      if pageRequest === child { pageRequest = nil }
      Task { await child.close() }
    }
    try await child.write(encode(request))
    let raw = try await child.next()
    try check(ticket)
    return raw
  }

  func refresh(_ ticket: UUID) async throws {
    try check(ticket)
    guard connected, !provider.isDevice, !refreshing, Date() >= nextPoll else { return }
    refreshing = true
    defer { if generation == ticket { refreshing = false } }
    var seconds =
      provider == .instagram ? 300 : provider == .linkedIn ? 120 : provider == .telegram ? 30 : 12
    if let direct {
      let events = try await direct.read()
      try await apply(events, ticket: ticket, snapshot: true)
    } else {
      guard let session else { throw BridgeError.authorization }
      var request: Object = [
        "session": try parse(session), "known": checkpoints,
        "refreshBefore": Int64(Date().timeIntervalSince1970 * 1000) - 86_400_000,
      ]
      if provider == .telegram { request["action"] = "sync" }
      let raw = try await pageCall(request, ticket)
      let obj = try parse(raw)
      guard obj["error"] == nil else { throw BridgeError.authorization }
      let batch = try BridgeBatch.page(provider, ownerID: owner, data: raw)
      if let auth = obj["session"] as? Object { self.session = try encode(auth) }
      let threads = obj["chats"] as? [Object] ?? []
      blocked = Set(
        threads.compactMap { $0["readOnly"] as? Bool == true ? $0["id"] as? String : nil })
      let events = try await batch.receive()
      try await apply(events, ticket: ticket)
      let now = Int64(Date().timeIntervalSince1970 * 1000)
      for thread in threads.prefix(1200) {
        guard let key = thread["id"] as? String, let stamp = thread["stamp"] as? String else {
          continue
        }
        checkpoints[key] = ["stamp": stamp, "checked": now, "startReached": true, "photoAt": now]
      }
      if let cooldown = obj["limited"] as? Int, cooldown > 0 {
        seconds = max(seconds, min(cooldown, 86400))
        nextPoll = Date().addingTimeInterval(Double(seconds))
      }
    }
    try check(ticket)
    status = "Connected"
    warning = nil
    if poller == nil {
      poller = Task { [weak self] in
        while !Task.isCancelled {
          do {
            try await Task.sleep(for: .seconds(seconds))
            guard let self, self.generation == ticket else { return }
            try await self.refresh(ticket)
          } catch is CancellationError { return } catch {
            guard let self, self.generation == ticket else { return }
            self.fail(ticket, "Sync stopped. Check permissions or sign in again.")
            return
          }
        }
      }
    }
  }
}
