import XCTest

/// 실제 릴레이 서버로 온라인 대전을 확인한다.
/// 시뮬레이터의 앱이 방을 만들고, 테스트 코드가 별도 WebSocket으로 그 방에 들어가 상대 역할을 한다.
@MainActor
final class OnlinePlayTests: XCTestCase {

    /// 테스트 쪽 상대 플레이어 (서버 프로토콜을 직접 말한다)
    private final class Peer {
        let task: URLSessionWebSocketTask

        init(url: URL) {
            task = URLSession.shared.webSocketTask(with: url)
            task.resume()
        }

        func send(_ json: [String: Any]) async throws {
            let data = try JSONSerialization.data(withJSONObject: json)
            try await task.send(.string(String(decoding: data, as: UTF8.self)))
        }

        func receive() async throws -> [String: Any] {
            guard case .string(let text) = try await task.receive(),
                  let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { return [:] }
            return json
        }

        /// 상대(앱)가 둔 칸
        func receiveMove() async throws -> Int? {
            let message = try await receive()
            return (message["move"] as? [String: Any])?["cell"] as? Int
        }
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func cell(_ index: Int) -> XCUIElement { app.buttons["cell-\(index)"] }

    private var app: XCUIApplication!

    /// 앱 화면에 해당 칸의 말이 나타날 때까지 기다린다
    private func waitForMark(_ index: Int, _ symbol: String) {
        let marked = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "cell-\(index)", symbol)).firstMatch
        XCTAssertTrue(marked.waitForExistence(timeout: 10), "\(index)번 칸에 \(symbol)가 나타나지 않았습니다")
    }

    func testOnlineGameAgainstPeer() async throws {
        app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ko)", "-AppleLocale", "ko_KR"]
        app.launch()

        app.buttons.matching(NSPredicate(format: "label CONTAINS '온라인 대전'")).firstMatch.tap()
        app.buttons["방 만들기"].tap()

        // 무료 서버가 잠들어 있으면 깨어나는 데 최대 1분 정도 걸린다
        let codeLabel = app.staticTexts["createdRoomCode"]
        XCTAssertTrue(codeLabel.waitForExistence(timeout: 120), "방코드가 나타나지 않았습니다")
        let code = codeLabel.label
        XCTAssertEqual(code.count, 6)
        shot("21 온라인 방 만들기")

        // 테스트가 상대가 되어 입장
        let peer = Peer(url: URL(string: "wss://reverse-chess-server.onrender.com")!)
        try await peer.send(["type": "join", "code": code, "game": "tictactoe"])
        let joined = try await peer.receive()
        XCTAssertEqual(joined["type"] as? String, "joined")
        let start = try await peer.receive()
        let first = try XCTUnwrap(start["first"] as? Int)
        let peerIsX = first == (joined["player"] as? Int)

        // 서로 두 수씩 둔다 (앱: 0, 1 / 상대: 15, 14). 누가 먼저든 순서대로 진행
        XCTAssertTrue(app.staticTexts["status"].waitForExistence(timeout: 10))
        let appSymbol = peerIsX ? "O" : "X", peerSymbol = peerIsX ? "X" : "O"
        for (appCell, peerCell) in [(0, 15), (1, 14)] {
            if peerIsX {
                try await peer.send(["type": "move", "move": ["cell": peerCell]])
                waitForMark(peerCell, peerSymbol)
                cell(appCell).tap()
                let relayed = try await peer.receiveMove()
                XCTAssertEqual(relayed, appCell, "앱의 수가 상대에게 전달되지 않았습니다")
            } else {
                cell(appCell).tap()
                let relayed = try await peer.receiveMove()
                XCTAssertEqual(relayed, appCell, "앱의 수가 상대에게 전달되지 않았습니다")
                try await peer.send(["type": "move", "move": ["cell": peerCell]])
                waitForMark(peerCell, peerSymbol)
            }
            waitForMark(appCell, appSymbol)
        }
        shot("22 온라인 대국 중")

        // 상대가 나가면 앱이 알려 준다
        peer.task.cancel(with: .goingAway, reason: nil)
        let left = app.staticTexts["상대가 나가서 대국이 끝났습니다"]
        XCTAssertTrue(left.waitForExistence(timeout: 15), "상대 퇴장이 표시되지 않았습니다")
        shot("23 상대 퇴장")
    }
}
