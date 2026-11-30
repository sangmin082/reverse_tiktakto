import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 2인용 온라인 대전 클라이언트.
/// 릴레이 서버와 WebSocket(JSON)으로 통신한다. 방을 만들면 6자리 방코드를 받고,
/// 상대가 코드로 입장하면 대국이 시작된다. 엔진이 결정적이므로 서버는 수를 해석하지 않고
/// 상대에게 그대로 전달만 한다.
@MainActor
@Observable
final class RoomClient {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        /// 방 생성 완료 — 상대 입장 대기 중
        case waitingForOpponent(code: String)
        /// 매칭 완료 — 첫 판에서 내가 둘 쪽 (선공 = X, 서버가 무작위 배정)
        case matched(me: Player)
        case opponentLeft
        case failed(Failure)
    }

    enum Failure: Equatable {
        case cannotConnect
        case disconnected
        case roomNotFound
        case roomFull
        case server(String)
    }

    /// 상대가 보낸 메시지
    enum RemoteEvent: Equatable {
        case move(Int)
        case rematch
    }

    private(set) var state: ConnectionState = .idle
    /// 상대의 수·재대국 요청이 도착하면 호출된다
    @ObservationIgnored var onRemoteEvent: ((RemoteEvent) -> Void)?
    /// 상대가 방을 나가거나 연결이 끊기면 호출된다
    @ObservationIgnored var onOpponentLeft: (() -> Void)?

    @ObservationIgnored private let serverURL: URL
    @ObservationIgnored private var task: URLSessionWebSocketTask?
    @ObservationIgnored private var myIndex: Int?

    init(serverURL: URL = OnlineConfig.serverURL) {
        self.serverURL = serverURL
    }

    // MARK: 서버 프로토콜 메시지

    /// 서버가 해석하지 않고 상대에게 그대로 전달하는 내용
    private struct Payload: Codable {
        var cell: Int?
        var rematch: Bool?
    }

    private struct ServerMessage: Decodable {
        let type: String
        let code: String?
        let player: Int?
        let first: Int?
        let move: Payload?
        let message: String?
        let reason: String?
    }

    private struct ClientMessage: Encodable {
        let type: String
        var game: String? = nil
        var code: String? = nil
        var move: Payload? = nil
    }

    // MARK: 연결

    func createRoom() {
        connect { [weak self] in
            await self?.send(ClientMessage(type: "create", game: OnlineConfig.gameID))
        }
    }

    func joinRoom(code: String) {
        let normalized = code.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        connect { [weak self] in
            await self?.send(ClientMessage(type: "join", game: OnlineConfig.gameID, code: normalized))
        }
    }

    func sendMove(_ cell: Int) {
        Task { await send(ClientMessage(type: "move", move: Payload(cell: cell))) }
    }

    func sendRematch() {
        Task { await send(ClientMessage(type: "move", move: Payload(rematch: true))) }
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        myIndex = nil
        state = .idle
    }

    private func connect(then onOpen: @escaping () async -> Void) {
        close()
        state = .connecting
        let task = URLSession.shared.webSocketTask(with: serverURL)
        self.task = task
        task.resume()
        Task {
            await onOpen()
            await receiveLoop(task)
        }
    }

    // MARK: 수신

    private func receiveLoop(_ task: URLSessionWebSocketTask) async {
        while self.task === task {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let decoded = try? JSONDecoder().decode(ServerMessage.self, from: data) else { continue }
                handle(decoded)
            } catch {
                guard self.task === task else { return }
                switch state {
                case .matched:
                    state = .opponentLeft
                    onOpponentLeft?()
                case .waitingForOpponent:
                    state = .failed(.disconnected)
                case .connecting:
                    state = .failed(.cannotConnect)
                default:
                    break
                }
                self.task = nil
                return
            }
        }
    }

    private func handle(_ msg: ServerMessage) {
        switch msg.type {
        case "room":
            myIndex = msg.player
            if let code = msg.code { state = .waitingForOpponent(code: code) }
        case "joined":
            myIndex = msg.player
        case "start":
            // first = 선공(X) 플레이어의 인덱스
            guard let myIndex, let first = msg.first else { return }
            state = .matched(me: myIndex == first ? .x : .o)
        case "move":
            if let cell = msg.move?.cell {
                onRemoteEvent?(.move(cell))
            } else if msg.move?.rematch == true {
                onRemoteEvent?(.rematch)
            }
        case "left":
            state = .opponentLeft
            onOpponentLeft?()
        case "error":
            switch msg.reason {
            case "room_not_found": state = .failed(.roomNotFound)
            case "room_full": state = .failed(.roomFull)
            default: state = .failed(.server(msg.message ?? msg.reason ?? ""))
            }
        default:
            break
        }
    }

    private func send(_ message: ClientMessage) async {
        guard let task else { return }
        do {
            let data = try JSONEncoder().encode(message)
            try await task.send(.string(String(decoding: data, as: UTF8.self)))
        } catch {
            if self.task === task, case .connecting = state { state = .failed(.cannotConnect) }
        }
    }
}
