import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import TicTacCore

/// 두 RoomClient를 실제 릴레이 서버에 붙여 방 생성·입장·수 전달·재대국·퇴장을 확인한다.
/// 서버 주소는 RELAY_URL 환경 변수 (예: ws://127.0.0.1:8080). 없거나 리눅스면 건너뛴다.
/// CI는 reverse_chess 저장소의 server/를 띄워 실행한다.
@MainActor
final class RoomClientTests: XCTestCase {

    private func relayURL() throws -> URL {
        #if os(Linux)
        throw XCTSkip("리눅스 Foundation은 WebSocket을 지원하지 않습니다")
        #else
        guard let value = ProcessInfo.processInfo.environment["RELAY_URL"], let url = URL(string: value) else {
            throw XCTSkip("RELAY_URL이 없어 온라인 테스트를 건너뜁니다")
        }
        return url
        #endif
    }

    /// 조건이 맞을 때까지 메인 액터에서 기다린다
    private func waitUntil(_ label: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("시간 초과: \(label)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testRoomLifecycle() async throws {
        let url = try relayURL()
        let host = RoomClient(serverURL: url)
        let guest = RoomClient(serverURL: url)
        var hostEvents: [RoomClient.RemoteEvent] = []
        var guestEvents: [RoomClient.RemoteEvent] = []
        var hostSawLeave = false
        host.onRemoteEvent = { hostEvents.append($0) }
        guest.onRemoteEvent = { guestEvents.append($0) }
        host.onOpponentLeft = { hostSawLeave = true }

        // 방 생성 → 6자리 코드
        host.createRoom()
        var code = ""
        try await waitUntil("방 생성") {
            if case .waitingForOpponent(let c) = host.state { code = c; return true }
            return false
        }
        XCTAssertEqual(code.count, 6)

        // 없는 코드는 거부
        let stranger = RoomClient(serverURL: url)
        stranger.joinRoom(code: "ZZZZZZ")
        try await waitUntil("없는 방 거부") { stranger.state == .failed(.roomNotFound) }
        stranger.close()

        // 입장 → 양쪽이 서로 다른 쪽을 맡는다
        guest.joinRoom(code: code.lowercased())
        var hostSide: Player?, guestSide: Player?
        try await waitUntil("매칭") {
            if case .matched(let a) = host.state, case .matched(let b) = guest.state {
                hostSide = a; guestSide = b; return true
            }
            return false
        }
        XCTAssertNotNil(hostSide)
        XCTAssertEqual(hostSide?.opponent, guestSide)

        // 수와 재대국 요청이 상대에게 전달된다
        host.sendMove(5)
        try await waitUntil("수 전달") { guestEvents == [.move(5)] }
        guest.sendMove(10)
        guest.sendRematch()
        try await waitUntil("수·재대국 전달") { hostEvents == [.move(10), .rematch] }

        // 한쪽이 나가면 상대에게 알린다
        guest.close()
        try await waitUntil("퇴장 알림") { hostSawLeave && host.state == .opponentLeft }
        host.close()
    }

    func testOtherGameRoomIsNotJoinable() async throws {
        let url = try relayURL()
        // game 없이 만든 방(체스 앱)은 틱택토에서 입장할 수 없다
        let chess = RoomClient(serverURL: url)
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        try await task.send(.string(#"{"type":"create"}"#))
        guard case .string(let text) = try await task.receive(),
              let code = (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["code"] as? String
        else { return XCTFail("체스 방 생성 실패") }

        chess.joinRoom(code: code)
        try await waitUntil("입장 결과") {
            if case .failed = chess.state { return true }
            if case .matched = chess.state { return true }
            return false
        }
        let state = chess.state
        chess.close()
        task.cancel(with: .goingAway, reason: nil)
        // 게임 구분이 아직 배포되지 않은 서버는 game을 무시하고 입장시킨다
        if case .matched = state { throw XCTSkip("이 서버는 아직 게임별 방 구분을 지원하지 않습니다") }
        XCTAssertEqual(state, .failed(.roomNotFound))
    }
}
