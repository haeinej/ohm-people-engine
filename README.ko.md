# ohm People Engine

[English](README.md) · 개발자 프리뷰 · macOS 15 이상 · Swift 6

여러 메신저의 대화를 한 화면에서 읽는 macOS 앱을 만들기 위한 엔진과 Swift SDK입니다. 예제에서는 Team과 Chat에 각각 Sam이라는 사람이 있습니다. 두 대화를 한 타임라인에 모아도 사람과 메시지 출처는 따로 유지됩니다.

## 1. 앱 실행하기

Xcode 16 이상 또는 호환되는 명령줄 도구가 필요합니다. 메신저 계정, API 키, 개발자 서명 인증서 없이 실행할 수 있습니다.

```sh
git clone https://github.com/haeinej/ohm-people-engine.git
cd ohm-people-engine
./scripts/inbox.sh
```

**Team**과 **Chat**을 번갈아 선택한 다음 **Link chats**를 누르세요. 두 채널의 기록이 한 화면에 나타납니다. 채널을 선택하고 메시지를 추가한 뒤 **Split chats**를 누르면 각 메시지가 어느 대화에 남는지 확인할 수 있습니다. 메시지는 외부로 전송되지 않습니다. 실행할 때마다 새 임시 저장소를 사용하므로 테스트용 문구만 입력하세요.

- `./scripts/demo.sh`로 터미널에서 두 소스의 기록을 합치고 중복 이벤트를 확인합니다.
- `./scripts/check.sh`로 Swift 테스트, 예제 앱의 데이터 모델, SDK 연동, 강제 종료 후 재시작, 일부 기록 손상 시 동작을 검사합니다. Python 3.9 이상과 Git이 필요합니다.

## 메신저 브릿지

[설치와 연결 예제](Bridges/README.md) · [Swift 브릿지 SDK](Sources/PeopleBridges) · [통합 테스트 코드](Sources/Smoke/BridgeSmoke.swift)

| 연결 방식 | 서비스 |
|---|---|
| 전용 워커 | Telegram, Instagram, LinkedIn, WhatsApp, KakaoTalk |
| 공용 워커 | LINE, Google Messages, Messenger, Slack, Reddit, Bluesky, X, Signal |
| Swift 읽기 전용 | Matrix 참여 중인 비암호화 방, iMessage 사용자가 지정한 DB 복사본 |

기본 예제에는 외부 의존성이 없습니다. 실제 연결 코드를 빌드하려면 필요한 워커만 선택하세요. 앱 타깃에 `.product(name: "PeopleBridges", package: "ohm-people-engine")`을 추가하면 수신 데이터를 기존 SDK로 가져올 수 있습니다.

```sh
# Telegram은 Python 3.13 환경에서 설치합니다.
python3.13 -m venv .venv
. .venv/bin/activate
python3 -m pip install -r Bridges/Telegram/requirements.txt
./scripts/build-workers.sh Telegram

# Go 1.27.5 환경에서 필요한 이름만 선택합니다.
./scripts/build-workers.sh Instagram LinkedIn WhatsApp KakaoTalk Embedded
```

Signal은 별도 네이티브 라이브러리가 필요합니다. [설치 안내](Bridges/README.md#install-only-the-workers-you-use)를 참고하세요. 로그인 화면, 세션 보관, 재연결은 호스트 앱에서 구현합니다. KakaoTalk 등에서 새 기기를 연결하면 다른 기기의 로그인에 영향을 줄 수 있습니다.

실계정 로그인을 검증하지 않은 개발자 프리뷰입니다. Swift 워커 인터페이스는 인증과 읽기만 제공합니다. 일부 워커 원본에는 외부 전송 기능도 있으니 테스트 계정으로만 평가하세요. 편집·삭제가 기존 복사본에 자동 반영되지 않으며, 기록 재구성이 필요하다는 오류가 발생하면 동기화를 중단하세요.

## 2. 새 메신저 연결하기

[터미널 예제](Sources/Demo/Demo.swift)의 DemoConnector부터 살펴보세요. 메신저에서 가져온 기록을 [InboxEvent](Sources/PeopleSDK/Connector.swift)로 바꿔 반환하면 됩니다.

```swift
import PeopleSDK

struct Notes: PeopleConnector {
    let network = "Notes"
    let ownerID = "sample-owner"

    func receive() async throws -> [InboxEvent] {
        [.init(conversationID: "thread-1", displayName: "Sam", messageID: "1",
               timestamp: 1_760_000_000_000, mine: false, text: "점심에 만날까요?")]
    }
}

func load(_ inbox: PeopleClient) async throws -> [PeopleAPI.Message] {
    try await inbox.sync(from: Notes())
    guard let room = try await inbox.conversations().first(where: { $0.network == "Notes" })
        else { return [] }
    return try await inbox.messages(in: room.route, limit: 20)
}
```

- **계정 구분** — 한 저장소에서 하나의 network 이름은 한 계정에만 연결됩니다. 영문, 숫자, 중간 공백, 점, 밑줄, 하이픈으로 1~64자 이름을 정하세요. 대화 ID는 계정 안에서, 메시지 ID는 대화 안에서 고유해야 합니다. 시간은 Unix 밀리초입니다.
- **재시도** — 이벤트마다 따로 저장합니다. 전체 동기화에 성공한 뒤에만 원본 메신저의 읽기 위치를 갱신하세요. 같은 이벤트를 다시 넣어도 중복 저장되지 않습니다. 같은 ID의 내용을 바꾸는 요청은 거부됩니다.
- **기록 읽기** — 최신순으로 1~200건씩 읽습니다. 마지막 메시지의 cursor를 다음 요청의 `before:`에 넘기세요. 검색은 여러 페이지를 읽을 수 있습니다. 요청 하나의 전체 JSON 크기는 최대 4,096바이트입니다.
- **대화 합치기** — [예제 앱](Sources/Inbox/InboxModel.swift)은 같은 chat ID를 가진 대화 경로를 한 화면에 표시합니다. 이름이 같아도 자동으로 사람을 합치지 않습니다. [SDK 통합 테스트](Sources/Smoke/Smoke.swift)에서 읽기 권한을 제한하고 회수하는 방법도 볼 수 있습니다.

## 3. 내 앱에서 실행하기

1. `swift build -c release --product people-engine`으로 엔진을 빌드합니다. `swift build -c release --show-bin-path`로 출력 폴더를 확인하세요. SDK와 같은 커밋에서 빌드한 신뢰할 수 있는 실행 파일을 준비합니다.
2. 이 저장소와 나란히 있는 Swift 패키지의 의존성에 `.package(path: "../ohm-people-engine")`을, 앱 타깃의 의존성에 `.product(name: "PeopleSDK", package: "ohm-people-engine")`을 추가합니다. 엔진 실행 파일은 별도로 배치합니다.
3. [Demo.main](Sources/Demo/Demo.swift)처럼 본인 소유의 빈 폴더(권한 0700, 심볼릭 링크를 해소한 경로)와 임의의 32바이트 키를 준비합니다. `try PeopleClient(executable: executable, source: .workspace(directory: directory, key: key))`로 열고 종료 시 `await inbox.close()`를 호출합니다. 기록을 유지하려면 앱이 키를 안전하게 보관하고 매번 같은 키로 열어야 합니다.
4. 엔진은 앱이 시작하는 별도 프로세스입니다. 표준 입출력 파이프로 통신하며 입력이 닫히면 종료됩니다. 기본 예제는 실제 계정에 접속하지 않고 상시 백그라운드 서비스도 설치하지 않습니다. 실제 인증 정보는 직접 구현하는 커넥터 안에서 관리하세요.

[보안 및 개인정보 안내](SECURITY.md)를 확인하세요. 기존 앱의 데이터 폴더나 실제 로그인 세션을 예제에 연결하지 마세요.

## 라이선스

현재 열람 및 평가를 위한 개발자 프리뷰입니다. 재사용 라이선스는 아직 결정되지 않았으며, 코드 재사용·재배포·상업적 이용에 관한 별도 허가는 부여하지 않았습니다.
