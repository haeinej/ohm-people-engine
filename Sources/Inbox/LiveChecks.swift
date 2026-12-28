#if DEBUG
  import Foundation
  import PeopleSDK
  import PeopleBridges

  @MainActor enum LiveChecks {
    static func run() async throws {
      let fm = FileManager.default
      let root = try LiveStore.scratch()
      defer { try? fm.removeItem(at: root) }
      let fixture = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(
        "scripts/worker_fixture.py")
      for path in [
        ".build/bridges/WhatsApp", ".build/bridges/KakaoTalk", ".build/bridges/Embedded",
        ".build/bridges/Instagram", ".build/bridges/LinkedIn",
        "Bridges/Telegram/telegram_worker.py", ".venv/bin/python3",
      ] {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if path.hasSuffix("python3") {
          try fm.createSymbolicLink(atPath: url.path, withDestinationPath: "/usr/bin/python3")
        } else {
          try fm.copyItem(at: fixture, to: url)
          try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
      }
      for provider in BridgeProvider.allCases {
        let account = LiveAccount(provider, root: root)
        defer { account.stop() }
        var submissions = 0
        switch provider {
        case .instagram, .linkedIn:
          try await account.webSession(
            provider == .instagram ? ["ds_user_id": "sample"] : ["login": "sample"],
            account.generation)
        case .matrix, .iMessage:
          account.direct = DirectChannel(
            read: {
              [
                InboxEvent(
                  conversationID: "room", displayName: "Example", messageID: "one", timestamp: 1000,
                  mine: false, text: "hello")
              ]
            },
            send: { target, text, _ in
              guard target == "room", text == "test" else { throw BridgeError.malformed }
              submissions += 1
            })
          try account.bind("sample")
          try await account.refresh(account.generation)
        default:
          account.start(values: ["api": "1", "hash": "fixture"])
        }
        for _ in 0..<300 {
          if account.passwordRequired { account.submit(["password": UUID().uuidString]) }
          if !account.fields.isEmpty { account.submit(["name": "sample"]) }
          if !account.messages.isEmpty && !account.refreshing { break }
          if account.warning != nil { break }
          try await Task.sleep(for: .milliseconds(30))
        }
        guard account.owner == "sample", account.messages.map(\.text) == ["hello"],
          account.room?.id == "room"
        else {
          print("Offline receive failed for \(provider.rawValue)")
          throw BridgeError.disconnected
        }
        account.draft = "test"
        guard let intent = account.intent else { throw BridgeError.malformed }
        account.draft = "changed"
        await account.confirm(intent)
        guard account.sending == nil, account.delivery.hasPrefix("The conversation changed") else {
          throw BridgeError.malformed
        }
        account.draft = "test"
        guard let approved = account.intent else { throw BridgeError.malformed }
        await account.confirm(approved)
        for _ in 0..<150 {
          if account.sending == nil && (!provider.isDevice || account.messages.count == 2) { break }
          try await Task.sleep(for: .milliseconds(30))
        }
        guard account.sending == nil, account.delivery.hasPrefix("Accepted"), account.intent == nil,
          !provider.isDevice || account.messages.last?.text == "test",
          account.direct == nil || submissions == 1
        else {
          print("Offline acknowledgement failed for \(provider.rawValue)")
          throw BridgeError.malformed
        }
        account.draft = "test"
        await account.confirm(approved)
        guard account.sending == nil, account.draft == "test", submissions <= 1 else {
          throw BridgeError.malformed
        }
        if account.direct != nil {
          account.direct = DirectChannel(
            read: { [] },
            send: { _, _, _ in
              try await Task.sleep(for: .seconds(5))
              submissions += 1
            })
          guard let pending = account.intent else { throw BridgeError.malformed }
          let inFlight = Task { await account.confirm(pending) }
          try await Task.sleep(for: .milliseconds(40))
          guard account.sending == pending.id else { throw BridgeError.malformed }
          await account.stop().value
          await inFlight.value
          guard submissions == 1 else { throw BridgeError.malformed }
        } else {
          await account.stop().value
        }
        await account.confirm(approved)
        guard !account.connected, account.rooms.isEmpty, account.sending == nil else {
          throw BridgeError.malformed
        }
        print(
          "Offline \(provider.rawValue): receive, confirm, dispatch, acknowledgement, disconnect OK"
        )
      }
    }
  }
#endif
