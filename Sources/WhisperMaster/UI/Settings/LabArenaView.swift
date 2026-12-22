import SwiftUI

/// The Arena tab: every model in the run rated head to head, with how sure the
/// rating is, beside what it costs, and the one button that makes the pick.
///
/// **The table is the answer and the vote is how it gets better.** Ratings come
/// from `LabArenaBoard` (pairwise outcomes, Bradley-Terry, a bootstrap interval).
/// The cases the rules cannot separate go to the blind vote sheet behind "Vote",
/// and each vote replaces a tie in the same fit, so the table moves as you vote.
/// Two rows whose intervals overlap are not a ranking, and the bars show it.
struct LabArenaView: View {
    let lab: LabController

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if let run = lab.activeRun, let board = lab.arenaBoard {
                actions(run: run, board: board)
                table(board, run: run)
            } else if lab.runner.isRunning {
                LabEmptyState(
                    title: "Ranked when the run ends",
                    detail: "The head-to-head table waits for every model to finish.")
            } else {
                LabEmptyState(
                    title: "Two models needed",
                    detail: "Run a suite with two or more models to rank them head to head.")
            }
        }
        .sheet(isPresented: Binding(get: { lab.isVoting }, set: { lab.isVoting = $0 })) {
            LabArenaVoteSheet(lab: lab)
        }
    }

    // MARK: Actions

    private func selected(_ board: LabArenaBoard) -> LabArenaBoard.Row? {
        board.rows.first { $0.id == lab.arenaSelectedID } ?? board.rows.first
    }

    private func actions(run: LabRun, board: LabArenaBoard) -> some View {
        let row = selected(board)
        let model = row.flatMap { row in lab.allModels.first { $0.id == row.id } }
        let slot = LabArenaSlot(lab: lab, model: model, role: run.suite.requiredRole)
        return HStack(spacing: Theme.Space.sm) {
            Spacer(minLength: 0)
            Button(board.duels.isEmpty ? "No tied cases to vote on" : "Vote on \(board.duels.count) tied cases") {
                lab.isVoting = true
            }
            .secondaryButton()
            .disabled(board.duels.isEmpty)
            Button(slot.title) { slot.apply() }
                .primaryButton()
                .disabled(!slot.isEnabled)
                .nativeTooltip(slot.tooltip)
        }
    }

    // MARK: Table

    private func table(_ board: LabArenaBoard, run: LabRun) -> some View {
        let scale = LabArenaScale(rows: board.rows)
        return VStack(spacing: 0) {
            header
            ForEach(Array(board.rows.enumerated()), id: \.element.id) { index, row in
                RowDivider()
                rowView(row, rank: index + 1, run: run, scale: scale,
                        isSelected: row.id == (selected(board)?.id))
            }
            RowDivider()
            Text(footnote(board, run: run))
                .font(Typography.monoSmall)
                .foregroundStyle(Theme.textFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
        }
        .padding(.horizontal, Theme.Space.lg)
        .card()
    }

    private var header: some View {
        HStack(spacing: 0) {
            cell("#", width: 22, align: .leading)
            cell("Model", width: 160, align: .leading)
            cell("Rating", width: 54)
            cell("95%", width: 118, align: .center)
            cell("Pass", width: 62)
            cell("p50", width: 58)
            cell("Peak GPU", width: 72)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.textFaint)
        .font(Typography.kicker)
        .padding(.vertical, 8)
    }

    private func rowView(
        _ row: LabArenaBoard.Row, rank: Int, run: LabRun, scale: LabArenaScale, isSelected: Bool
    ) -> some View {
        let result = run.result(modelID: row.id)
        let model = lab.allModels.first { $0.id == row.id }
        let standing = row.standing
        return Button {
            lab.arenaSelectedID = row.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 0) {
                    value("\(rank)", width: 22, align: .leading)
                    HStack(spacing: 6) {
                        Text(standing.modelName)
                            .font(Typography.caption)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        if let badge = model?.railTag { RowTag(badge) }
                    }
                    .frame(width: 160, alignment: .leading)
                    value(String(format: "%.0f", standing.rating), width: 54)
                    LabArenaInterval(row: row, scale: scale)
                        .frame(width: 102, height: 8)
                        .padding(.horizontal, 8)
                    value(result.map { "\($0.passed)/\($0.total)" } ?? "—", width: 62)
                    value(result.map { LabFormat.milliseconds($0.p50LatencyMs) } ?? "—", width: 58)
                    value(result.map { LabFormat.bytes($0.peakGPUBytes) } ?? "—", width: 72)
                    Spacer(minLength: 0)
                }
                Text(record(standing))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Theme.textFaint)
                    .padding(.leading, 22)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                    .fill(isSelected ? Theme.accentSoft : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .padding(.horizontal, -6)
        .accessibilityLabel("\(rank). \(standing.modelName), rating \(Int(standing.rating.rounded()))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func record(_ standing: LabArena.Standing) -> String {
        var parts = ["W \(standing.wins)", "L \(standing.losses)", "T \(standing.ties)"]
        if standing.votes > 0 { parts.append("\(standing.votes) vote\(standing.votes == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private func footnote(_ board: LabArenaBoard, run: LabRun) -> String {
        let cases = run.models.first?.total ?? 0
        var line = "1000 is the field average. Bars: \(LabArenaBoard.resamples) resamples of the \(cases) cases."
        if board.voteCount > 0 { line += " \(board.voteCount) vote\(board.voteCount == 1 ? "" : "s") counted." }
        return line
    }

    private func cell(_ text: String, width: CGFloat, align: Alignment = .trailing) -> some View {
        Text(text).frame(width: width, alignment: align)
    }

    private func value(_ text: String, width: CGFloat, align: Alignment = .trailing) -> some View {
        Text(text)
            .font(Typography.monoSmall)
            .foregroundStyle(Theme.textSecondary)
            .frame(width: width, alignment: align)
    }
}

/// What the primary button does for the picked row: put the model in the slot
/// the suite measured, hand a slot back to what ships, or say why it can't.
@MainActor
private struct LabArenaSlot {
    let lab: LabController
    let model: LabModel?
    let role: LabRole

    private var roleWord: String { role == .assistant ? "the assistant" : "cleanup" }
    private var overridden: LabModel? { lab.overrideModel(for: role) }
    private var isShipped: Bool {
        guard let model else { return false }
        return role == .assistant ? model.provenance == .shippingAssistant : model.provenance == .shippingCleanup
    }

    /// True when this model is what the slot runs now.
    private var isCurrent: Bool {
        guard let model else { return false }
        if let overridden { return overridden.id == model.id }
        return isShipped
    }

    var title: String {
        guard let model else { return "Use for \(roleWord)" }
        if isCurrent { return "In use for \(roleWord)" }
        if isShipped { return "Go back to \(model.name)" }
        return "Use \(model.name) for \(roleWord)"
    }

    var isEnabled: Bool {
        guard let model, !isCurrent else { return false }
        return isShipped || lab.canUse(model, for: role)
    }

    var tooltip: String {
        guard let model else { return "" }
        if isCurrent { return "This build already runs \(model.name) for \(roleWord)." }
        if !isEnabled { return "\(model.name) is not on this Mac, or cannot run \(roleWord)." }
        return "Takes effect the next time the model loads. Dev builds only."
    }

    func apply() {
        guard let model, isEnabled else { return }
        lab.use(isShipped ? nil : model, for: role)
    }
}

/// One horizontal scale for every row's interval, so bars can be compared.
private struct LabArenaScale {
    let low: Double
    let high: Double

    init(rows: [LabArenaBoard.Row]) {
        let lo = rows.map(\.low).min() ?? 900
        let hi = rows.map(\.high).max() ?? 1100
        let pad = max(10, (hi - lo) * 0.08)
        low = lo - pad
        high = hi + pad
    }

    func x(_ rating: Double, width: CGFloat) -> CGFloat {
        guard high > low else { return width / 2 }
        return CGFloat((rating - low) / (high - low)) * width
    }
}

/// The 95% band as a soft bar with the rating as a tick. Hand-drawn, like every
/// shape in the lab, so it renders in the headless snapshot pass.
private struct LabArenaInterval: View {
    let row: LabArenaBoard.Row
    let scale: LabArenaScale

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let lo = scale.x(row.low, width: width)
            let hi = scale.x(row.high, width: width)
            let mid = scale.x(row.standing.rating, width: width)
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.surfaceSunken).frame(height: 1)
                Capsule().fill(Theme.accent2Soft)
                    .frame(width: max(2, hi - lo), height: 6)
                    .offset(x: lo)
                Rectangle().fill(Theme.accent2)
                    .frame(width: 2, height: 8)
                    .offset(x: min(max(0, mid - 1), width - 2))
            }
            .frame(height: proxy.size.height)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Vote sheet

/// The blind duel: what the models were handed, two outputs with no names, and
/// four answers. Names are shown for the vote just cast, never for the one on
/// screen. Words an output added that were not in its input are marked, since
/// an invented word is the first thing to look for.
struct LabArenaVoteSheet: View {
    let lab: LabController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let duel = lab.arenaBoard?.duels.first
        let remaining = lab.arenaBoard?.duels.count ?? 0
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Text(duel.map { "Case \($0.caseID)" } ?? "Nothing left to vote on")
                    .font(Typography.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                if remaining > 0 {
                    Text("\(remaining) left")
                        .font(Typography.monoSmall)
                        .foregroundStyle(Theme.textTertiary)
                }
            }

            if let reveal = lab.lastVoteReveal {
                Text("Last vote: A was \(reveal.left), B was \(reveal.right).")
                    .font(Typography.monoSmall)
                    .foregroundStyle(Theme.textSecondary)
            }

            if let duel {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Handed to the models")
                        .font(Typography.kicker)
                        .foregroundStyle(Theme.textFaint)
                    Text(duel.input)
                        .font(Typography.body)
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Space.md)
                .background(
                    RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                        .fill(Theme.surfaceSunken))

                HStack(alignment: .top, spacing: Theme.Space.md) {
                    output("A", duel.left.output, input: duel.input)
                    output("B", duel.right.output, input: duel.input)
                }

                HStack(spacing: Theme.Space.sm) {
                    pick("A is better", key: "1") { lab.vote(duel, pick: .left) }
                    pick("Tie", key: "2") { lab.vote(duel, pick: .tie) }
                    pick("B is better", key: "3") { lab.vote(duel, pick: .right) }
                    pick("Both wrong", key: "4") { lab.vote(duel, pick: .bothWrong) }
                    Spacer()
                    Button("Done") { dismiss() }
                        .textButton()
                        .keyboardShortcut(.cancelAction)
                }
            } else {
                Text("Every tie with different outputs has a vote. The table counts them.")
                    .font(Typography.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .primaryButton()
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(Theme.Space.lg)
        .frame(width: 720)
        .background(Theme.surface)
    }

    private func output(_ label: String, _ text: String, input: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(Typography.kicker)
                .foregroundStyle(Theme.textFaint)
            Text(LabArenaMarkup.added(text, against: input))
                .font(Typography.body)
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(Theme.Space.md)
        .card()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Output \(label): \(text)")
    }

    private func pick(_ title: String, key: Character, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(String(key))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Theme.textFaint)
                Text(title)
            }
        }
        .outlinedButton()
        .keyboardShortcut(KeyEquivalent(key), modifiers: [])
    }
}

/// Marks the words of an output that its input never had. Pure, so it is
/// tested on literals.
enum LabArenaMarkup {
    static func addedWords(_ output: String, against input: String) -> Set<Int> {
        let known = Set(words(input).map { $0.lowercased() })
        var marked: Set<Int> = []
        for (index, word) in words(output).enumerated() where !known.contains(word.lowercased()) {
            marked.insert(index)
        }
        return marked
    }

    static func added(_ output: String, against input: String) -> AttributedString {
        let marked = addedWords(output, against: input)
        var out = AttributedString()
        var wordIndex = 0
        for token in tokens(output) {
            var piece = AttributedString(token.text)
            if token.isWord {
                if marked.contains(wordIndex) {
                    piece.foregroundColor = Theme.accent2
                    piece.underlineStyle = .single
                }
                wordIndex += 1
            }
            out += piece
        }
        return out
    }

    private static func words(_ text: String) -> [String] {
        tokens(text).filter(\.isWord).map(\.text)
    }

    /// Words (letters, digits, apostrophes) and the runs between them, in order,
    /// so the output is rebuilt exactly.
    private static func tokens(_ text: String) -> [(text: String, isWord: Bool)] {
        var out: [(String, Bool)] = []
        var current = ""
        var inWord = false
        for char in text {
            let isWordChar = char.isLetter || char.isNumber || char == "'" || char == "\u{2019}"
            if current.isEmpty {
                inWord = isWordChar
            } else if isWordChar != inWord {
                out.append((current, inWord))
                current = ""
                inWord = isWordChar
            }
            current.append(char)
        }
        if !current.isEmpty { out.append((current, inWord)) }
        return out
    }
}
