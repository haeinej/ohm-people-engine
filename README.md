# ohm People Engine

[한국어 가이드](README.ko.md) · Developer preview · macOS 15+ · Swift 6

Build a local inbox that brings messages from multiple services into one timeline. The sample has two people named Sam, one on each channel. Switch channels, link the chats, add a local reply, then split them again. Each message keeps its original channel.

## Try the inbox

Install Xcode 16+ or compatible command line tools. No accounts, signing identity, API keys or external packages are required.

```sh
git clone https://github.com/haeinej/ohm-people-engine.git
cd ohm-people-engine
./scripts/inbox.sh
```

Choose **Team** or **Chat**. Click **Link chats** to read both together. The selector now chooses where to add a local message. **Split chats** restores separate views. The demo uses a new temporary workspace each run. Use synthetic text only.

- `./scripts/demo.sh` runs the same idea in Terminal and demonstrates replaying events.
- `./scripts/check.sh` runs Swift tests, the inbox model, SDK integration, restart and damaged-history checks. Requires Python 3.9+ and Git.
- [SwiftUI inbox](Sources/Inbox) · [CLI example](Sources/Demo/Demo.swift) · [SDK](Sources/PeopleSDK) · [Service](Sources/PeopleEngine)

## Optional messenger bridges

[Install and connect the 15 adapters](Bridges/README.md) · [Swift bridge SDK](Sources/PeopleBridges) · [Integration example](Sources/Smoke/BridgeSmoke.swift)

Telegram, Instagram, LinkedIn, WhatsApp and KakaoTalk have dedicated workers. Signal, LINE, Google Messages, Messenger, Slack, Reddit, Bluesky and X use one shared worker. Matrix and iMessage have read-only Swift adapters. External dependencies install separately. The host supplies sign-in UI and credential storage. Real account operation is unverified.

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
4. Keep authentication and provider cursors in your own adapter. The examples only simulate incoming messages and local replies. The optional bridge library is separate from the demo. No always-on daemon is installed.

Read [security and privacy](SECURITY.md) before evaluating with any sensitive data.

## License

No reuse license has been selected. This preview is published for inspection and evaluation. No additional permission to reuse, redistribute or commercialize the code is granted at this time.
