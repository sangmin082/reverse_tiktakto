import SwiftUI
import Observation

enum GameMode: Hashable {
    case vsBot(BotLevel)
    case twoPlayer
    /// 온라인 대전 — 첫 판에서 내가 둘 쪽
    case online(Player)
}

/// 한 판의 진행을 관리한다: 사람 입력, 봇·온라인 상대 차례, 무르기, 재대국, 전적 기록.
@MainActor
@Observable
final class GameModel {
    let mode: GameMode
    private(set) var game: Game
    /// 컴퓨터·온라인 대전에서 내가 잡은 쪽 (판마다 선·후공을 번갈아 맡는다)
    private(set) var humanSide: Player = .x
    private(set) var isThinking = false
    private(set) var opponentLeft = false
    @ObservationIgnored private var botTask: Task<Void, Never>?
    @ObservationIgnored private let client: RoomClient?

    init(mode: GameMode, client: RoomClient? = nil) {
        self.mode = mode
        self.client = client
        game = Game(variant: .square4)
        if case .online(let me) = mode {
            humanSide = me
            client?.onRemoteEvent = { [weak self] event in self?.handleRemote(event) }
            client?.onOpponentLeft = { [weak self] in
                self?.opponentLeft = true
                Haptics.failure()
            }
        }
    }

    var isOnline: Bool {
        if case .online = mode { return true }
        return false
    }

    var botLevel: BotLevel? {
        if case .vsBot(let level) = mode { return level }
        return nil
    }

    /// 상대(컴퓨터 또는 온라인 상대)가 있는 대전인지
    var hasOpponent: Bool { botLevel != nil || isOnline }

    var isBotTurn: Bool { botLevel != nil && game.toMove != humanSide && !game.isOver }
    var isRemoteTurn: Bool { isOnline && game.toMove != humanSide && !game.isOver }
    var canTap: Bool { !game.isOver && !isBotTurn && !isRemoteTurn && !isThinking && !opponentLeft }

    /// 온라인에서는 판이 끝난 뒤에만, 상대가 남아 있을 때만 새 판을 시작할 수 있다
    var canRematch: Bool { isOnline ? game.isOver && !opponentLeft : true }

    var canUndo: Bool {
        // 온라인 대전은 무르기 없음 (양쪽 판이 어긋나지 않도록)
        guard !isThinking, !isOnline else { return false }
        // 컴퓨터 대전: 사람이 둔 수가 하나라도 있어야 무를 수 있다
        if botLevel != nil { return game.moves.count >= (humanSide == .x ? 1 : 2) }
        return !game.moves.isEmpty
    }

    func start() {
        if isBotTurn { runBot() }
    }

    func tap(_ cell: Int) {
        guard canTap, game.canPlay(cell) else { return }
        game.play(cell)
        if isOnline { client?.sendMove(cell) }
        Haptics.move()
        afterMove()
    }

    func undo() {
        guard canUndo else { return }
        botTask?.cancel()
        isThinking = false
        game.undo()
        // 컴퓨터 대전에서는 사람 차례가 될 때까지 한 수 더 무른다
        if botLevel != nil, game.toMove != humanSide { game.undo() }
        Haptics.tap()
    }

    /// 새 판. 컴퓨터·온라인 대전이면 선·후공을 바꾼다. 온라인이면 상대에게도 알린다.
    func rematch() {
        guard canRematch else { return }
        if isOnline { client?.sendRematch() }
        startNextGame()
    }

    private func startNextGame() {
        botTask?.cancel()
        isThinking = false
        if hasOpponent { humanSide = humanSide.opponent }
        game = Game(variant: .square4)
        start()
    }

    /// 상대가 보낸 수·재대국 요청. 양쪽 판은 같은 수열을 따르므로 항상 일치한다.
    private func handleRemote(_ event: RoomClient.RemoteEvent) {
        switch event {
        case .move(let cell):
            guard isRemoteTurn, game.canPlay(cell) else { return }
            game.play(cell)
            Haptics.move()
            afterMove()
        case .rematch:
            // 둘이 동시에 '한 판 더'를 누르면 먼저 시작된 새 판을 그대로 쓴다
            guard game.isOver else { return }
            startNextGame()
        }
    }

    private func afterMove() {
        if let result = game.result {
            if let level = botLevel {
                Stats.add(result, human: humanSide, level: level)
                result.winner == humanSide ? Haptics.success() : Haptics.failure()
            } else if isOnline {
                result.winner == humanSide ? Haptics.success() : Haptics.failure()
            } else {
                Haptics.failure()
            }
            return
        }
        if isBotTurn { runBot() }
    }

    private func runBot() {
        guard let level = botLevel else { return }
        let position = game.position
        isThinking = true
        botTask = Task { [weak self] in
            let started = Date()
            let move = await Task.detached(priority: .userInitiated) {
                Bot.chooseMove(in: position, level: level)
            }.value
            // 너무 빨리 두면 어색하므로 최소한의 '생각 시간'을 둔다
            let minimum = 0.45 - Date().timeIntervalSince(started)
            if minimum > 0 { try? await Task.sleep(for: .seconds(minimum)) }

            guard let self, !Task.isCancelled, self.game.position == position, let move else { return }
            self.isThinking = false
            self.game.play(move)
            Haptics.move()
            self.afterMove()
        }
    }
}

struct GameScreen: View {
    @State private var model: GameModel
    @AppStorage("showDangerHints") private var showDangerHints = true

    init(mode: GameMode) {
        _model = State(initialValue: GameModel(mode: mode))
    }

    init(model: GameModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        ZStack {
            Theme.paper.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                    .padding(.top, 8)

                Spacer(minLength: 16)

                BoardView(
                    position: model.game.position,
                    lastMove: model.game.lastMove,
                    losingLine: model.game.result?.losingLine ?? [],
                    dangerMask: dangerMask,
                    isInteractive: model.canTap,
                    onTap: { model.tap($0) }
                )
                .padding(.horizontal, 8)

                Spacer(minLength: 16)

                footer
                    .padding(.bottom, 16)
            }
            .padding(.horizontal, 20)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("4×4 · 3목이면 패배")
                .font(.system(.subheadline, design: .serif, weight: .semibold))
                .foregroundStyle(Theme.ink)
            }
        }
        .toolbarBackground(Theme.paper, for: .navigationBar)
        .onAppear { model.start() }
    }

    /// 사람 차례일 때만 위험 칸을 보여 준다
    private var dangerMask: UInt32 {
        guard showDangerHints, model.canTap else { return 0 }
        return model.game.position.poisonMask(for: model.game.toMove)
    }

    // MARK: - 상단: 차례 / 결과

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                sideBadge(.x)
                Text("vs")
                    .font(.system(.footnote, design: .serif))
                    .italic()
                    .foregroundStyle(Theme.inkSoft)
                sideBadge(.o)
            }

            statusText
                .accessibilityIdentifier("status")
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(model.game.result == nil ? Theme.ink : Theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(height: 28)
                .animation(.default, value: model.game.result)
        }
    }

    private func sideBadge(_ player: Player) -> some View {
        let isTurn = model.game.toMove == player && !model.game.isOver
        return HStack(spacing: 8) {
            MarkView(player: player)
                .frame(width: 18, height: 18)
            Text(sideName(player))
                .font(.system(.subheadline, weight: isTurn ? .bold : .regular))
                .foregroundStyle(isTurn ? Theme.ink : Theme.inkSoft)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isTurn ? Theme.color(for: player) : .clear)
                .frame(height: 2)
        }
    }

    private func sideName(_ player: Player) -> LocalizedStringKey {
        if player == model.humanSide, model.hasOpponent { return "나" }
        if model.isOnline { return "상대" }
        if model.botLevel != nil { return "컴퓨터" }
        return player == .x ? "X 선공" : "O 후공"
    }

    @ViewBuilder
    private var statusText: some View {
        if model.opponentLeft {
            Text("상대가 나가서 대국이 끝났습니다")
        } else if let result = model.game.result {
            if let winner = result.winner {
                if model.isOnline {
                    winner == model.humanSide ? Text("승리! 상대가 줄을 완성했습니다") : Text("패배… 줄을 완성하고 말았습니다")
                } else if model.botLevel != nil {
                    winner == model.humanSide ? Text("승리! 컴퓨터가 줄을 완성했습니다") : Text("패배… 줄을 완성하고 말았습니다")
                } else {
                    winner == .x ? Text("X 승리! O가 줄을 완성했습니다") : Text("O 승리! X가 줄을 완성했습니다")
                }
            } else {
                Text("무승부 — 아무도 줄을 만들지 않았습니다")
            }
        } else if model.isThinking {
            Text("컴퓨터가 생각 중…")
        } else if model.isRemoteTurn {
            Text("상대 차례입니다")
        } else if model.hasOpponent {
            Text("당신 차례입니다")
        } else {
            model.game.toMove == .x ? Text("X 차례") : Text("O 차례")
        }
    }

    // MARK: - 하단: 무르기 / 새 판 / 힌트

    private var footer: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                if !model.isOnline {
                    Button("무르기") { model.undo() }
                        .buttonStyle(InkButtonStyle())
                        .disabled(!model.canUndo || model.game.isOver)
                        .opacity(model.canUndo && !model.game.isOver ? 1 : 0.35)
                }

                // 온라인에서는 판이 끝난 뒤에만 '한 판 더' (선·후공을 바꿔 둘이 함께 새 판)
                if model.canRematch {
                    Button { model.rematch() } label: { model.game.isOver ? Text("한 판 더") : Text("새로 시작") }
                        .buttonStyle(InkButtonStyle(filled: model.game.isOver))
                }
            }
            .frame(minHeight: 48)

            HStack {
                Toggle(isOn: $showDangerHints) {
                    Text("위험한 칸 표시")
                        .font(.footnote)
                        .foregroundStyle(Theme.inkSoft)
                }
                .tint(Theme.accent)
            }

            if let level = model.botLevel {
                let record = Stats.record(for: level)
                if record.total > 0 {
                    HStack(spacing: 6) {
                        Text(level.label)
                        Text("전적 \(record.wins)승 \(record.losses)패 \(record.draws)무")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.inkSoft)
                }
            }
        }
    }
}
