#if os(iOS)
import SwiftUI
import ControlCore

/// Root view of the iPhone companion. Hosts the pairing gate and, once
/// paired, the session list. The app shell (`@main`) embeds exactly this.
public struct CompanionRootView: View {
    @State private var model: CompanionAppModel
    /// Free (LAN-only) vs paid (off-LAN). The free app shell passes `.lanOnly`;
    /// it both gates the model and hides the relay-pairing affordance below.
    /// No default — the app shell must choose explicitly (see `CompanionApp.swift`).
    private let edition: CompanionEdition

    public init(edition: CompanionEdition) {
        self.edition = edition
        _model = State(initialValue: CompanionAppModel(edition: edition))
    }

    public var body: some View {
        NavigationStack {
            switch model.phase {
            case .unpaired:
                PairingView(model: model, edition: edition)
            case .paired:
                if let open = ProcessInfo.processInfo.environment["CT_DEMO_OPEN"],
                   let id = model.sessions.first(where: { $0.id.agentLocalID == open })?.id {
                    // Demo hook: jump straight into one session's card for a
                    // deterministic screenshot of the approve/deny surface.
                    SessionDetailView(model: model, id: id)
                } else {
                    PairedHomeView(model: model)
                }
            case .reconnecting:
                PairedHomeView(model: model)
            }
        }
        .onAppear {
            // UI-test / demo hook: `CT_DEMO_AUTOPAIR=1` lands straight on the
            // session list (used to screenshot the populated state headlessly).
            if model.phase == .unpaired,
               ProcessInfo.processInfo.environment["CT_DEMO_AUTOPAIR"] == "1" {
                model.startDemoPairing()
            }
        }
    }
}

// MARK: - Pairing

struct PairingView: View {
    let model: CompanionAppModel
    /// Free (LAN-only) builds omit the relay-pairing UI entirely.
    let edition: CompanionEdition
    @State private var code: String = ""
    // Persisted so a custom relay survives relaunch/unpair. Empty by default —
    // there is no deployed relay, and the old `127.0.0.1` placeholder was
    // meaningless on a physical phone (loopback = the phone itself).
    @AppStorage("relayHubURL") private var hubURL: String = ""
    @State private var showRelayOption = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "lock.iphone")
                .font(.system(size: 54))
                .foregroundStyle(.tint)
            VStack(spacing: 8) {
                Text("Pair with your Mac")
                    .font(.title2.weight(.semibold))
                Text("Enter the six digits shown on the Mac. End-to-end encrypted; pairing happens directly over your Wi-Fi.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal)

            TextField("000000", text: $code)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(.title, design: .monospaced))
                .frame(maxWidth: 200)

            Button {
                Task {
                    await model.startLANPairing(pairingCode: code)
                }
            } label: {
                if model.isPairingInFlight {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Text("Pair over Wi-Fi")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
            }
            .disabled(model.isPairingInFlight)
            .buttonStyle(.borderedProminent)
            .padding(.horizontal)

            Button {
                model.startDemoPairing()
            } label: {
                Text("Use Demo Mode")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(model.isPairingInFlight)
            .padding(.horizontal)

            // Off-LAN: pair through the Cloudflare relay by URL. Present ONLY in
            // the paid build — the free (lanOnly) edition omits this entirely, so
            // there is no relay affordance to reach (and the model fails closed if
            // `startHubPairing` is ever called anyway).
            if edition.offLANEnabled {
                DisclosureGroup("Pair through a relay instead", isExpanded: $showRelayOption) {
                    VStack(spacing: 12) {
                        TextField("https://your-relay.workers.dev", text: $hubURL)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.system(.footnote, design: .monospaced))

                        Button {
                            Task {
                                await model.startHubPairing(pairingCode: code, hubURL: hubURL)
                            }
                        } label: {
                            Text("Pair with Hub")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.isPairingInFlight)
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
                .padding(.horizontal)
            }

            if let error = model.pairingError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Label(edition.offLANEnabled
                  ? "Wi-Fi pairing needs no relay and works with the internet down. The relay option pairs across different networks. Demo mode is local loopback for UI testing."
                  : "Wi-Fi pairing needs no relay and works with the internet down. Demo mode is local loopback for UI testing.",
                  systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
            Spacer()
        }
        .navigationTitle("Reviewer 2")
    }
}

// MARK: - Paired home (session list)

struct PairedHomeView: View {
    let model: CompanionAppModel

    var body: some View {
        List {
            if model.attentionCount > 0 {
                Section {
                    ForEach(model.sessions.filter(\.requiresAttention)) { record in
                        NavigationLink(value: record.id) { SessionRow(record: record) }
                    }
                } header: {
                    Text("Needs you · \(model.attentionCount)")
                }
            }

            Section {
                ForEach(model.sessions.filter { !$0.requiresAttention }) { record in
                    SessionRow(record: record)
                }
            } header: {
                Text("Sessions")
            }

            if !model.fingerprintWords.isEmpty {
                Section {
                    Text(model.fingerprintWords.joined(separator: " "))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Pairing fingerprint")
                } footer: {
                    Text("Compare these six words with the Mac to confirm there's no machine-in-the-middle.")
                }
            }
        }
        .navigationTitle("Sessions")
        .navigationDestination(for: SessionIdentity.self) { id in
            SessionDetailView(model: model, id: id)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Unpair", role: .destructive) { model.unpair() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let note = model.lastActionNote {
                Label(note, systemImage: "checkmark.seal.fill")
                    .font(.footnote)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(.thinMaterial)
            }
        }
    }
}

struct SessionRow: View {
    let record: SessionRecord

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(tint)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).font(.body.weight(.medium))
                Text(record.summary.isEmpty ? statusText : record.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if record.requiresAttention {
                Text(statusText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private var tint: Color {
        switch record.stage {
        case .running: return .green
        case .awaitingApproval, .awaitingChoice: return .orange
        case .completed: return .secondary
        }
    }

    private var statusText: String {
        switch record.stage {
        case .running: return "Running"
        case .awaitingApproval: return "Needs approval"
        case .awaitingChoice: return "Needs a choice"
        case .completed: return "Done"
        }
    }
}

// MARK: - Session detail (the card)

struct SessionDetailView: View {
    let model: CompanionAppModel
    let id: SessionIdentity

    var body: some View {
        Group {
            if let card = model.approvalCard(for: id) {
                ApprovalCardView(card: card) { outcome in
                    model.resolveApproval(id, outcome)
                }
            } else if let choice = model.pendingChoice(for: id) {
                ChoiceCardView(prompt: choice.prompt) { index, label in
                    model.resolveChoice(id, optionIndex: index, optionLabel: label)
                }
            } else {
                ContentUnavailableView(
                    "Nothing pending",
                    systemImage: "checkmark.circle",
                    description: Text("This session isn't waiting on you right now."))
            }
        }
        .navigationTitle(model.record(for: id)?.title ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ApprovalCardView: View {
    let card: ApprovalCardModel
    let decide: (ApprovalOutcome) -> Void
    @State private var showDetail = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(card.title, systemImage: "exclamationmark.shield.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.orange)

                Text(card.summary).font(.body)

                if let path = card.affectedPath {
                    Label(path, systemImage: "folder")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                // The full "what you're approving" detail — the command, diff,
                // or content the tool would run. Mirrors the Mac island's
                // expandable body so the iPhone shows the same context, not
                // just a one-line summary.
                if let detail = card.body, !detail.isEmpty {
                    DisclosureGroup(isExpanded: $showDetail) {
                        ScrollView {
                            Text(detail)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                        .frame(maxHeight: 240)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(.secondarySystemBackground)))
                    } label: {
                        Label("What you're approving", systemImage: "doc.text.magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(.secondary)
                }

                VStack(spacing: 10) {
                    Button { decide(.allowOnce) } label: {
                        Text(card.primaryLabel).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button { decide(.allowAlways) } label: {
                        Text("Allow always").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) { decide(.deny) } label: {
                        Text(card.secondaryLabel).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 8)

                if !card.suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(card.suggestions, id: \.self) { suggestion in
                            Label(suggestion, systemImage: "lightbulb")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding()
        }
    }
}

struct ChoiceCardView: View {
    let prompt: ChoicePrompt
    let choose: (Int, String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(prompt.title, systemImage: "questionmark.circle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.blue)

                Text(prompt.summary).font(.body)

                VStack(spacing: 10) {
                    ForEach(Array(prompt.options.enumerated()), id: \.offset) { index, option in
                        Button { choose(index, option) } label: {
                            Text(option).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 8)
            }
            .padding()
        }
    }
}
#endif
