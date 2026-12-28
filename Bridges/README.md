# Messenger bridges

[한국어 시작 가이드](../README.ko.md#메신저-브릿지) · [Swift adapter source](../Sources/PeopleBridges) · [Offline integration example](../Sources/Smoke/BridgeSmoke.swift)

The optional `PeopleBridges` Swift library connects the inbox to 15 provider formats. Thirteen use isolated worker programs. Two are Swift adapters. Run `./scripts/start.sh` at the checkout root to prepare the workers and launch the [example app](../Sources/Inbox). The default demo stays offline. The host app owns login UI, user consent, account selection, key storage and reconnects. There is no preconfigured account.

| Service | Adapter and source | Host responsibility |
|---|---|---|
| Telegram | [Python worker](Telegram/telegram_worker.py) · page | Own API credentials, QR and possible two-step verification |
| Instagram | [Go worker](Instagram/sync.go) · page | Isolated user-authorized web session |
| LinkedIn | [Go worker](LinkedIn/main.go) · page | Isolated web sign-in followed by sync |
| WhatsApp | [Go worker](WhatsApp/main.go) · device | QR pairing |
| KakaoTalk | [Go worker](KakaoTalk/main.go) · device | Experimental QR and device confirmation. Pairing can affect other desktop sessions |
| Signal | [Embedded](Embedded/signal.go) · device | Optional native library and QR |
| LINE | [Embedded](Embedded/providers.go) · device | QR. Use a dedicated test account |
| Google Messages | [Embedded](Embedded/providers.go) · device | QR |
| Messenger | [Embedded](Embedded/providers.go) · device | Provider login challenge |
| Slack | [Embedded](Embedded/providers.go) · device | Email flow. Workspace SSO can be unsupported |
| Reddit | [Embedded](Embedded/providers.go) · device | Provider input flow |
| Bluesky | [Embedded](Embedded/providers.go) · device | Account and app password |
| X | [Embedded](Embedded/providers.go) · device | Isolated web sign-in. Additional verification can be unsupported |
| Matrix | [MatrixInbox](../Sources/PeopleBridges/Matrix.swift) | Dedicated HTTPS homeserver account, plaintext rooms only |
| iMessage | [MessagesSnapshot](../Sources/PeopleBridges/Messages.swift) | The Mac Messages login, account login value and user-selected chat.db. Reading may require Full Disk Access. Sending needs Automation permission. Standalone snapshots remain read-only |

## Start offline

Run `./scripts/check.sh` at the repository root. It uses synthetic frames, a temporary SQLite database and a local pipe. It starts local fixture processes for the 13 external workers and injects synthetic transports for the two native adapters. It never signs in to a provider. In your host target add `.product(name: "PeopleBridges", package: "ohm-people-engine")` alongside `PeopleSDK`.

This example handles one page from an authenticated Telegram, Instagram or LinkedIn worker. Keep the expected account ID from the user-approved connection. Never derive it from the same untrusted page you are about to validate.

```swift
import Foundation
import PeopleSDK
import PeopleBridges

func importPage(_ bytes: Data, provider: BridgeProvider, account: String,
                into inbox: PeopleClient) async throws {
    let batch = try BridgeBatch.page(provider, ownerID: account, data: bytes)
    try await inbox.sync(from: batch)
}
```

For a complete runnable example with overlapping IDs, see [BridgeSmoke.swift](../Sources/Smoke/BridgeSmoke.swift). The tests use [synthetic Matrix and Messages snapshots](../Tests/PeopleSDKTests/BridgeTests.swift).

## Install only the workers you use

Commands run from the checkout root. No provider packages, native archives or compiled executables are bundled. First-time installs require access to the pinned upstream packages. Tested on Apple Silicon with Go 1.27.5, Python 3.13 and the macOS command line developer tools with a separate installation directory.

**Telegram**

```sh
python3.13 -m venv .venv
. .venv/bin/activate
python3 -m pip install -r Bridges/Telegram/requirements.txt
./scripts/build-workers.sh Telegram
```

This runs mock tests and a local startup probe. For the host, use the virtual environment's Python executable and the absolute path to `Bridges/Telegram/telegram_worker.py`. Keep the virtual environment path intact when constructing the executable URL.

**Go workers**

```sh
./scripts/build-workers.sh Instagram LinkedIn WhatsApp KakaoTalk
./scripts/build-workers.sh Embedded
```

Each name is optional. Binaries go in `.build/bridges/`. The builder runs Go tests and offline startup checks. It applies device encryption for KakaoTalk and a Bluesky compatibility fix to temporary copies of dependencies, leaving the module cache unchanged. Use the build script for these two workers.

**Signal** is optional. The default Embedded build contains seven providers. The full app setup automatically requests the pinned native archive on Apple Silicon. For manual setup, separately obtain the matching macOS arm64 `libsignal_ffi.a` from a trusted source. See the [upstream build project](https://mau.dev/tulir/gomuks-build-docker) and the pinned SHA-256 in [build-workers.sh](../scripts/build-workers.sh). A different digest stops the build. The upstream artifact can change or become unavailable.

```sh
SIGNAL_LIB_DIR="/absolute/path/to/library-directory" ./scripts/build-workers.sh Embedded
```

## Host integration

Use [WorkerPipe](../Sources/PeopleBridges/WorkerPipe.swift) on a dedicated serial queue. It performs blocking I/O. Supply a trusted executable from your build, verify it before use, and close the pipe on failure or cancellation. The host must handle QR codes, login fields and session renewal privately. Avoid existing browser profiles. Do not send raw frames to agents, analytics, logs or the engine.

**Page workers** use one process per request. For Telegram use `.telegram(script:)`. A login request uses action `login` with your API credentials. Handle QR and password challenges in the host. For Instagram and LinkedIn choose `.page`. LinkedIn first accepts a `login` object and returns a session. When an authorized session is available, call `write` with `session`, `known` (initially an empty dictionary) and `refreshBefore` (Unix milliseconds). Include `action` set to `sync` for Telegram. Read one response with `read()`, check provider errors and cooldowns, validate its account binding, store any renewed session securely, and import the normalized page. Advance checkpoints after a successful import.

**Device workers** use `.device(profile:key:pair:)`. Create a dedicated empty 0700 directory with a resolved path and generate a random 32-byte key for each device. Use `pair: true` only after explicit approval. On resume, use the original profile, same key and `pair: false`. A failed enrollment should be retried in a fresh profile. Never automatically re-pair after a disconnect.

Handle challenges in a trusted UI. On first pairing, confirm the returned identity with the user. For subsequent connections compare against the saved account. Pass the identity frame and subsequent frames to one `DeviceStream` in order. After identity verification KakaoTalk expects a `resume` command with an `after` dictionary. Close on unexpected identity or failed authentication. A stream is bound to one worker lifetime.

```swift
import Foundation
import PeopleSDK
import PeopleBridges

func importFrames(_ frames: [Data], account: String, into inbox: PeopleClient) async throws {
    var stream = try DeviceStream(.whatsApp, ownerID: account)
    for frame in frames {
        if let batch = try stream.accept(frame) {
            try await inbox.sync(from: batch)
        }
    }
}
```

**Native Swift adapters** implement `PeopleConnector` directly. Call `inbox.sync(from:)` with a `MatrixInbox(server:user:accessToken:)` or a `MessagesSnapshot(file:account:beforeRowID:limit:)`. Matrix checks the supplied user and requests a recent window of up to 50 messages per joined room. The snapshot initializer never discovers the system store. The app uses the separate selectedMessagesDatabase initializer only after a file selection. Use Command-Shift-G in the picker to select your own `~/Library/Messages/chat.db`. Only the selected Mac account can be read. The app dispatches plain text using Messages, with Apple event parameters instead of interpolated script text. It expects a standalone, consistent database with the columns in [Messages.swift](../Sources/PeopleBridges/Messages.swift). Rich attributed messages, reactions, attachments and SMS are omitted. Use `page().lastRowID` for older rows.

## Limits and review

- This is a developer preview. Tests cover local protocols, initialization and synthetic data. Real account login, live delivery and provider compatibility are unverified. No production login UI is bundled.
- The generic Swift pipe accepts login and read requests. The example uses a dedicated `BridgeConnection.sendText` method for confirmed sends and checks device acknowledgements against the request ID. Sessions and drafts are isolated per service. The underlying worker protocols can also change a real account.
- The app uses short-lived, separately keyed stores. Quitting does not revoke linked devices. It does not reconnect automatically on the next launch. Telegram, Instagram and LinkedIn poll periodically. Matrix and iMessage refresh a bounded recent window. Matrix rechecks that the selected joined room is unencrypted before sending a plaintext message using the [Matrix client-server API](https://spec.matrix.org/latest/client-server-api/#put_matrixclientv3roomsroomidsendeventtypetxnid).
- The engine appends events. A changed message can conflict with an earlier import. Device edits, deletes, clears and expiring chats can require reconciliation. On `reconciliationRequired`, stop the stream, quarantine that workspace and rebuild from a newly authorized snapshot. Previously imported copies do not automatically disappear. Avoid sensitive or disappearing conversations.
- Each encoded engine request must fit in 4,096 bytes. Larger events fail. A batch may have committed earlier events. Do not advance the provider cursor on failure.
- The project's reuse license is undecided. External software retains its own terms. Inspect the pinned Go manifests, checksums, upstream license exceptions and provider terms before distributing any build. [KakaoTalk dependency notice](KakaoTalk/LICENSE.mooo) covers the corresponding upstream material. No provider endorsement or redistribution clearance is claimed.
