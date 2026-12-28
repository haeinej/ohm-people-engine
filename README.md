# ohm People Engine

[한국어 가이드](README.ko.md) · Developer preview · macOS 15+ · Swift 6

A Swift inbox with 15 optional messenger adapters. Open the offline demo or connect your own test accounts, choose a conversation and review a text before sending it.

## Run the Mac example

Tested on Apple Silicon. Use macOS 15+, Git, Xcode 16+ or compatible command line tools and preferably Python 3.13.

```sh
git clone https://github.com/haeinej/ohm-people-engine.git
cd ohm-people-engine
./scripts/start.sh
```

The first run uses the network and can take several minutes and a few GB of disk space. It creates a local Python environment, downloads a pinned Go toolchain and provider dependencies, builds workers and opens a locally ad hoc signed app. Go and Signal archives are checked against pinned hashes. Signal requires the matching Apple Silicon library. Watch the terminal for unavailable workers. Run `./scripts/inbox.sh` for later launches or to skip dependency installation.

1. **Local demo** runs without accounts. Try linking Team and Chat. Its messages stay local.
2. Choose a service in **Accounts**, authorize reading and select **Continue**. Follow the QR, form or private web flow. On a web sign-in, finish on the provider's site before selecting **Connect**. See [requirements by service](Bridges/README.md).
3. Select a conversation, enter text and click **Review send**. Check the account, chat ID and text. **Send** requests a real external message. Acknowledgement does not guarantee recipient delivery. Check the original app if the result is uncertain. There is no automatic resend.
4. **Disconnect** ends the local session. Local login material and message history are temporary. Revoke linked devices separately with the provider.

**Use dedicated test accounts.** New pairings can affect other desktop sessions, especially KakaoTalk and LINE. Real account compatibility and end-to-end delivery have not been verified. Provider challenges, unsupported SSO and rate limits can prevent sign-in. Some services poll for recent text rather than streaming. Edits, deletions, large messages and attachments are incomplete.

- `./scripts/check.sh` runs synthetic tests across 15 account flows, the engine, pagination and restart. No real sign-in or external sending.
- `./scripts/inbox.sh --check-ui` cycles through account panes in a local debug window and exits.
- `./scripts/demo.sh` runs the offline CLI example.
- [SwiftUI app](Sources/Inbox) · [Account flows](Sources/Inbox/Connections.swift) · [Send confirmation](Sources/Inbox/Delivery.swift) · [SDK](Sources/PeopleSDK)

## Messenger bridges

[Setup by provider](Bridges/README.md) · [Swift bridge SDK](Sources/PeopleBridges) · [Integration example](Sources/Smoke/BridgeSmoke.swift)

Telegram, Instagram, LinkedIn, WhatsApp and KakaoTalk have dedicated workers. Signal, LINE, Google Messages, Messenger, Slack, Reddit, Bluesky and X share one worker. Matrix and iMessage use native Swift adapters. The host controls the sign-in and send UI.

## Add a source

Start with [DemoConnector](Sources/Demo/Demo.swift). Give your connector a stable namespace and map a batch of messages to [InboxEvent](Sources/PeopleSDK/Connector.swift).

```swift
import PeopleSDK

struct Notes: PeopleConnector {
    let network = "Notes"
    let ownerID = "sample-owner"

    func receive() async throws -> [InboxEvent] {
        [.init(conversationID: "thread-1", displayName: "Sam", messageID: "1",
               timestamp: 1_760_000_000_000, mine: false, text: "Lunch at noon?")]
    }
}

func load(_ inbox: PeopleClient) async throws -> [PeopleAPI.Message] {
    try await inbox.sync(from: Notes())
    guard let room = try await inbox.conversations().first(where: { $0.network == "Notes" })
        else { return [] }
    return try await inbox.messages(in: room.route, limit: 20)
}
```

- **IDs** — Use one owner per network in a workspace. Use 1–64 ASCII letters, digits, internal spaces, dots, underscores or hyphens for the network. Keep conversation IDs stable within an account and message IDs stable within a conversation. Timestamps are Unix milliseconds.
- **Retries** — Each event commits separately. Advance your provider cursor only after the whole sync succeeds. Exact replays count as accepted without creating duplicates. Conflicting message changes are rejected. The current ingest API is append-only.
- **History** — Pages are newest first, with 1–200 rows. Pass the last cursor as `before:` to load older rows. A search can scan multiple pages. The entire encoded request must fit in 4,096 bytes.
- **Links** — The service returns one route per source conversation. Group routes by `chat` for the timeline. A shared name never merges identities. See [toggleLink](Sources/Inbox/InboxModel.swift) for reversible chat links and [the integration example](Sources/Smoke/Smoke.swift) for scoped readers.

## Host the engine

The host owns a [PeopleClient](Sources/PeopleSDK/PeopleSDK.swift) actor. Each client starts a companion process over private pipes. There is no network listener. The process ends when its input closes.

1. Build the companion with `swift build -c release --product people-engine`. Find it under `swift build -c release --show-bin-path`. Use a trusted executable from the same revision as the SDK.
2. For a local SwiftPM project next to this checkout, add `.package(path: "../ohm-people-engine")` to package dependencies and `.product(name: "PeopleSDK", package: "ohm-people-engine")` to target dependencies. The library does not bundle the executable.
3. Follow [Demo.main](Sources/Demo/Demo.swift) to create an empty, user-owned directory (mode 0700, resolved path), generate a random 32-byte key, then open `try PeopleClient(executable: executable, source: .workspace(directory: directory, key: key))`. Call `await inbox.close()` on exit. A persistent workspace requires the same key on every launch. Key storage belongs to the host.
4. Keep authentication and provider cursors in your own adapter. Use the Local demo for simulated traffic. Account panes can send real messages. No always-on daemon is installed.

Read [security and privacy](SECURITY.md) before evaluating with any sensitive data.

## License

No reuse license has been selected. This preview is published for inspection and evaluation. No additional permission to reuse, redistribute or commercialize the code is granted at this time.
