# ohm People Engine

[English](README.md) · 개발자 프리뷰 · macOS 15 이상 · Swift 6

하나의 macOS 앱에서 여러 메신저에 연결하고 대화를 선택해 텍스트를 주고받는 Swift 예제입니다. 개발자 프리뷰이며 실계정별 로그인 성공이나 메시지 전달은 검증하지 않았습니다.

## 1. 앱 실행하기

Apple Silicon Mac, macOS 15 이상, Git, Xcode 16 이상 또는 호환되는 명령줄 도구와 Python 3.13을 권장합니다.

```sh
git clone https://github.com/haeinej/ohm-people-engine.git
cd ohm-people-engine
./scripts/start.sh
```

처음 실행하면 이 폴더 안에 Python 가상환경, Go 도구, 워커와 로컬 서명된 앱을 준비합니다. 인터넷 연결과 수 GB의 임시 공간이 필요할 수 있습니다. Signal은 Apple Silicon용 외부 라이브러리의 체크섬이 맞을 때만 켜집니다. 설치에 실패한 서비스가 있으면 터미널 출력을 확인하고 같은 명령으로 다시 시도하세요. 다음 실행은 `./scripts/inbox.sh`로 할 수 있습니다.

1. **Local demo**에서 Team과 Chat을 합쳤다가 분리해 보세요. 여기서 추가한 메시지는 외부로 전송되지 않습니다.
2. 왼쪽에서 서비스를 선택하고, 계정 읽기에 동의한 뒤 **Continue**를 누르세요. 로그인은 서비스에 따라 QR, 입력 폼, 전용 웹 창을 사용합니다. 웹 로그인은 공식 사이트에서 완료한 다음 **Connect**를 누릅니다.
3. 대화 목록에서 상대를 선택해 메시지를 입력합니다. **Review send**에서 보낼 계정, 대화 ID와 본문을 확인한 뒤 **Send**를 누르면 실제 외부 전송을 요청합니다. 응답이 불명확하면 원본 앱에서 확인하세요. 자동 재전송은 없습니다.
4. **Disconnect**로 로컬 연결을 종료합니다. 로그인 정보와 기록은 다음 실행에 복원되지 않습니다. 원본 메신저에 남은 기기 연결은 해당 서비스에서 해제하세요.

**별도 테스트 계정으로 시작하세요.** 카카오톡·LINE 등에서 새 기기를 연결하면 기존 PC 세션이 종료될 수 있습니다. 공식 앱의 모든 인증 방식이나 기능을 지원하지 않습니다.

| 서비스 | 연결에 필요한 것 |
|---|---|
| Telegram | 본인 API ID와 hash, QR 인증 및 필요한 경우 2단계 인증 |
| Instagram, LinkedIn, X | 앱 전용 비공개 로그인 창에서 서비스 인증 |
| WhatsApp, KakaoTalk, Signal, LINE, Google Messages | 공식 앱의 기기 연결 절차 |
| Messenger, Slack, Bluesky, Reddit | 서비스가 요청하는 입력이나 웹 인증. 추가 SSO나 보안 확인이 필요하면 중단될 수 있습니다 |
| Matrix | HTTPS 홈서버, 사용자 ID, 전용 토큰. 참여 중인 비암호화 방만 지원 |
| iMessage | 이 Mac의 메시지 앱에 미리 로그인하고 본인이 직접 `~/Library/Messages/chat.db`를 선택해야 합니다. 계정 로그인 값, 전체 디스크 접근 및 자동화 권한이 필요할 수 있습니다. SMS 제외 |

이 예제는 최근 대화의 일반 텍스트를 다룹니다. 서비스에 따라 주기적으로 새로고침하며, 편집·삭제 또는 전체 기록이 동기화되지 않을 수 있습니다. 긴 메시지나 일부 첨부는 원본 앱에서 확인하세요.

## 메신저 브릿지

[워커별 설치와 SDK 예제](Bridges/README.md) · [앱 로그인 처리](Sources/Inbox/Connections.swift) · [전송 확인](Sources/Inbox/Delivery.swift)

- `./scripts/check.sh`는 실제 로그인 없이 합성 데이터로 15개 서비스의 앱 동작과 엔진 재시작을 검사합니다.
- `./scripts/inbox.sh --check-ui`는 SwiftUI 창에서 15개 서비스 화면을 차례로 연 다음 종료합니다.
- `./scripts/demo.sh`는 터미널에서 로컬 대화 병합과 이벤트 중복 처리를 보여줍니다.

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
4. 엔진은 앱이 시작하는 별도 프로세스입니다. 표준 입출력 파이프로 통신하며 입력이 닫히면 종료됩니다. 앱을 열기만 해서는 실제 계정에 접속하지 않습니다. 새 커넥터에서도 인증 정보가 엔진 이벤트에 들어가지 않게 하세요.

[보안 및 개인정보 안내](SECURITY.md)를 확인하세요. 기존 앱의 데이터 폴더나 실제 로그인 세션을 예제에 연결하지 마세요.

## 라이선스

현재 열람 및 평가를 위한 개발자 프리뷰입니다. 재사용 라이선스는 아직 결정되지 않았으며, 코드 재사용·재배포·상업적 이용에 관한 별도 허가는 부여하지 않았습니다.
