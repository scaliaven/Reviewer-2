import SwiftUI
import ControlCore

/// The notch island. Clean-room UI built from `ControlCore`'s projection — not
/// lifted from any prior notch app.
///
/// Layout contract that defeats the jitter: the window is FIXED at the expanded
/// footprint and pinned to the top. This view top-anchors a black shape that
/// merges into the notch; only that shape grows/shrinks on hover, so the cursor
/// never falls out from under it. Everything outside the shape is transparent
/// and non-hit-testing, so clicks pass through to the desktop/menu bar.
struct IslandView: View {
    @ObservedObject var model: IslandModel
    let metrics: NotchMetrics
    var onDecision: (String, IslandDecision) -> Void
    var onSettings: () -> Void
    var onTurnOff: () -> Void
    var onQuit: () -> Void

    var body: some View {
        // Fill the window (which the controller sizes to the island's footprint)
        // and anchor the island to the top-center. Everything around it is clear
        // and non-interactive so nothing is reserved off the island.
        ZStack(alignment: .top) {
            Color.clear.allowsHitTesting(false)
            islandBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: island shape
    //   merged  → square top corners so a full-width body fuses into the notch.
    //   pill    → all-rounded, for the small detached nub shown when collapsed.

    private func islandShape(merged: Bool) -> UnevenRoundedRectangle {
        let top: CGFloat = merged ? (metrics.topInset > 0 ? 0 : 12) : 11
        let bottom: CGFloat = merged ? 18 : 11
        return UnevenRoundedRectangle(
            topLeadingRadius: top, bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
    }

    private var islandBody: some View {
        let expanded = model.expanded
        let active = model.hasAttention || model.sessionCount > 0
        // When a notch is present and nothing needs you, the island shrinks to
        // exactly the notch and hides *inside* it — no black bar hangs below the
        // notch, and there's no wide hover strip to accidentally trip the card
        // open while you're using the content right under the notch.
        let hiddenInNotch = metrics.topInset > 0 && !expanded && !active
        let merged = expanded || hiddenInNotch
        // Footprint comes from the shared layout so the drawn shape and the
        // clickable region (PassthroughHostingView) stay identical.
        let fp = IslandLayout.footprint(metrics: metrics, expanded: expanded,
                                        active: active, rows: model.rows.count)
        let width = fp.width
        let lip = fp.lip
        // Shadow + hairline only when the island is actually showing something,
        // so the idle state doesn't draw a halo/outline around the bare notch.
        let chrome = !hiddenInNotch

        return VStack(spacing: 0) {
            if metrics.topInset > 0 { Color.clear.frame(height: metrics.topInset) }
            if expanded { expandedContent } else if !hiddenInNotch { collapsedContent }
        }
        .frame(width: width, height: metrics.topInset + lip, alignment: .top)
        .background(
            islandShape(merged: merged).fill(Color.black)
                .shadow(color: .black.opacity(chrome ? 0.45 : 0),
                        radius: chrome ? 10 : 0, x: 0, y: chrome ? 4 : 0)
        )
        .overlay {
            if chrome {
                islandShape(merged: merged).stroke(Color.white.opacity(0.08), lineWidth: 1)
            }
        }
        .contentShape(islandShape(merged: merged))
    }

    // MARK: status lights (control-tower runway lights: green ▸ amber ▸ red)

    private let lightGreen = Color(red: 0.30, green: 0.86, blue: 0.42)
    private let lightAmber = Color(red: 1.00, green: 0.74, blue: 0.22)
    private let lightRed = Color(red: 1.00, green: 0.34, blue: 0.32)
    private var lightOff: Color { Color.white.opacity(0.28) }

    /// The light for one session: red = blocking on you, amber = waiting on you,
    /// green = running, off = done.
    private func light(for row: SessionRow) -> Color {
        if model.isLive(row) { return lightRed }
        switch row.stage {
        case .running: return lightGreen
        case .awaitingApproval, .awaitingChoice: return lightAmber
        case .completed: return lightOff
        }
    }

    /// The single header/summary light, by worst-case severity.
    private var statusColor: Color {
        if model.pairingActive { return lightAmber }
        if !model.liveDecisions.isEmpty { return lightRed }
        if model.attentionCount > 0 { return lightAmber }
        if model.sessionCount > 0 { return lightGreen }
        return lightOff
    }

    private var shownRows: [SessionRow] { Array(model.rows.prefix(3)) }
    private var extraCount: Int { max(model.rows.count - shownRows.count, 0) }

    // MARK: collapsed pill — centered status lights

    private var collapsedContent: some View {
        HStack(spacing: 6) {
            if model.rows.isEmpty {
                StatusLight(color: lightOff, lit: false, size: 7)
            } else {
                ForEach(shownRows) { row in
                    StatusLight(color: light(for: row),
                                lit: row.stage != .completed,
                                size: 7)
                }
                if extraCount > 0 {
                    Text("+\(extraCount)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    // MARK: expanded card

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                StatusDot(color: statusColor, active: model.hasAttention, size: 8)
                Text("Reviewer 2")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text(countLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                Button(action: onSettings) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .buttonStyle(.plain)
                .help("Open Reviewer 2 settings & iPhone pairing")
                Button(action: onTurnOff) {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .buttonStyle(.plain)
                .help("Turn off the island — keeps monitoring in the menu bar")
                Button(action: onQuit) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .buttonStyle(.plain)
                .help("Quit Reviewer 2")
            }

            Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)

            if model.pairingActive {
                pairingCard
            } else if model.rows.isEmpty {
                Text("waiting for a Claude session…")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.rows) { rowView($0) }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var countLabel: String {
        switch model.sessionCount {
        case 0: return "no sessions"
        case 1: return "1 session"
        default: return "\(model.sessionCount) sessions"
        }
    }

    private func rowView(_ row: SessionRow) -> some View {
        let live = model.isLive(row)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Group {
                    if row.isRunning {
                        Spinner(size: 8, color: lightGreen)
                    } else {
                        StatusLight(color: light(for: row), lit: row.stage != .completed, size: 7)
                    }
                }
                .frame(width: 9, alignment: .center)
                .padding(.top, 3)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.agent.uppercased())
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.5))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.10)))
                        if row.isRemote {
                            Text("SSH")
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .foregroundStyle(Color(red: 0.45, green: 0.78, blue: 1.0))
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.blue.opacity(0.22)))
                                .help("Remote session via SSH — host: \(row.host)")
                        }
                        Text(row.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        Text(stageLabel(row.stage))
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    if !row.detail.isEmpty {
                        let attention = row.isApproval || row.isChoice
                        HStack(alignment: .top, spacing: 4) {
                            Text((attention ? "⚠︎ " : "") + row.detail)
                                .font(.system(size: 10))
                                .foregroundStyle(attention ? .orange : .white.opacity(0.55))
                                .lineLimit(row.isChoice ? 3 : 2)
                            // Chevron to peek at a recorded (non-blocking)
                            // approval's detail; a live decision auto-expands.
                            if row.approvalBody != nil, !live {
                                Spacer(minLength: 0)
                                Button { model.toggleRowExpanded(row.id) } label: {
                                    Image(systemName: model.expandedRows.contains(row.id)
                                          ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                                .buttonStyle(.plain)
                                .help("Show what's being approved")
                            }
                        }
                    }
                    if let body = row.approvalBody,
                       live || model.expandedRows.contains(row.id) {
                        approvalBodyBlock(body)
                    }
                    if row.isChoice {
                        choiceBlock(row)
                    }
                }
            }
            if live, let id = row.approvalID {
                decisionButtons(approvalID: id)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(row.requiresAttention ? 0.08 : 0.03))
        )
    }

    /// A multi-option question shown *instead of* Allow/Deny: the options are
    /// listed read-only (the island can't answer a diverse-options question
    /// yet), with a hint to answer where the question lives. Forces you to look
    /// at the actual question rather than reach for a yes/no button.
    private func choiceBlock(_ row: SessionRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(row.choiceOptions.enumerated()), id: \.offset) { index, option in
                HStack(alignment: .top, spacing: 6) {
                    Text("\(index + 1).")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.4))
                    Text(option)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Label("Answer in your terminal", systemImage: "keyboard")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.orange.opacity(0.85))
                .padding(.top, row.choiceOptions.isEmpty ? 0 : 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .stroke(Color.orange.opacity(0.18), lineWidth: 1))
        .padding(.top, 2)
    }

    private func decisionButtons(approvalID id: String) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                decisionButton("Allow once", fill: Color.green.opacity(0.9), fg: .black) {
                    onDecision(id, .allowOnce)
                }
                decisionButton("Deny", fill: Color.white.opacity(0.14), fg: .white) {
                    onDecision(id, .deny)
                }
            }
            // Third option: approve and stop asking for this class this
            // session (Claude permission prompts are more than yes/no).
            decisionButton("Allow & don't ask again", fill: Color.green.opacity(0.18), fg: .white) {
                onDecision(id, .allowAlways)
            }
        }
        .padding(.leading, 15)
    }

    private func decisionButton(_ label: String, fill: Color, fg: Color,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(fill))
                .foregroundStyle(fg)
        }
        .buttonStyle(.plain)
    }

    /// The bounded, scrollable, monospaced "what you're approving" detail
    /// (Issue 4). Capped upstream by `HookEventMapper.toolBody`; the inner
    /// scroll keeps a long diff from blowing out the card.
    private func approvalBodyBlock(_ body: String) -> some View {
        ScrollView {
            Text(body)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.78))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(8)
        }
        .frame(maxHeight: 120)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .stroke(Color.white.opacity(0.08), lineWidth: 1))
        .padding(.top, 2)
    }

    // MARK: - Pairing card (inline code display under the notch)

    @ViewBuilder
    private var pairingCard: some View {
        switch model.pairingPhase {
        case .idle:
            EmptyView()
        case .generatingCode:
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.7)
                    .progressViewStyle(.circular)
                    .tint(.white.opacity(0.6))
                Text("Connecting to Hub…")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 12)
        case .awaitingPhone(let code, let roomID):
            VStack(spacing: 4) {
                Text(code)
                    .font(.system(size: 40, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.white)
                    .tracking(6)
                    .padding(.vertical, 4)
                Text("Room: \(roomID)")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.35))
                Text("Enter this code on your iPhone")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
        case .verifyFingerprint(let words):
            VStack(spacing: 6) {
                Text("Verify Fingerprint")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                Text(words.joined(separator: "  "))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
                HStack(spacing: 12) {
                    Button("Cancel") { model.resolveFingerprint(false) }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.red.opacity(0.8))
                        .padding(.horizontal, 16).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08)))
                    Button("Confirm") { model.resolveFingerprint(true) }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.green.opacity(0.18)))
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
        case .completed:
            Label("Paired", systemImage: "checkmark.seal.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
        case .failed(let error):
            Text(error)
                .font(.system(size: 9))
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
        }
    }

    private func stageLabel(_ stage: SessionStage) -> String {
        switch stage {
        case .running: return "running"
        case .awaitingApproval: return "needs you"
        case .awaitingChoice: return "choose"
        case .completed: return "done"
        }
    }
}

/// A small indeterminate spinner shown while a session is actively running.
private struct Spinner: View {
    var size: CGFloat = 8
    var color: Color = Color.white.opacity(0.7)
    @State private var spin = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.7)
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    spin = true
                }
            }
    }
}

/// A glowing status light (control-tower runway-light look). `lit` adds the
/// colored glow; an unlit light is a dim, glow-less dot (e.g. a finished session).
private struct StatusLight: View {
    let color: Color
    var lit: Bool = true
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: lit ? color.opacity(0.75) : .clear, radius: lit ? 3.5 : 0)
    }
}

/// A status dot that pulses while something needs attention.
private struct StatusDot: View {
    let color: Color
    let active: Bool
    var size: CGFloat = 8
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .scaleEffect(active && pulse ? 1.4 : 1.0)
            .opacity(active && pulse ? 0.55 : 1.0)
            .onAppear { if active { startPulse() } }
            .onChange(of: active) { _, now in
                pulse = false
                if now { startPulse() }
            }
    }

    private func startPulse() {
        withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }
}
