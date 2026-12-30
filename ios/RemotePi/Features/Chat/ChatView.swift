import SwiftUI
import UIKit
import Combine

/// Chat conversation screen: SwiftUI chrome around the UIKit transcript.
///
/// Observation is split so views only re-render for what they show:
/// - this view observes `ChatViewModel` (low-frequency state only);
/// - the status banner / stats / toolbar control observe `ChatLiveStatus`;
/// - the composer keeps its text in local `@State`;
/// - transcript rows bypass SwiftUI entirely (Combine → UITableView).
@MainActor
struct ChatView: View {
    let server: ServerConfig
    let session: SessionSummary
    private let client: APIClient
    @AppStorage("chatTextScale") private var textScale: Double = 1.0
    /// Per-session thinking / tool-call visibility (keyed by session id).
    @State private var showThinking = false
    @State private var showToolCalls = false
    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var viewModel: ChatViewModel
    @State private var selectedText: SelectableText?
    /// Contract §16 background shells. Held WITHOUT observation (badge,
    /// button and sheet observe it themselves), so its 10 s poll never
    /// re-renders the chat screen.
    @State private var shells: BackgroundShellsModel
    @State private var showShells = false
    @State private var openedImage: FullImageTarget?

    init(server: ServerConfig, session: SessionSummary) {
        self.server = server
        self.session = session
        let client = APIClient(baseURL: server.url ?? URL(string: "http://localhost")!,
                               token: server.token)
        self.client = client
        _viewModel = StateObject(wrappedValue: ChatViewModel(client: client, sessionId: session.id,
                                                             initialModel: session.model))
        _shells = State(initialValue: BackgroundShellsModel(service: client, sessionId: session.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            HostOwnershipBanner(status: viewModel.status, client: client, sessionId: session.id,
                                initialLive: session.live == true, initialPid: session.livePid)
            ChatTranscriptArea(viewModel: viewModel,
                               theme: theme,
                               textScale: textScale,
                               contentSize: dynamicTypeSize.uiContentSizeCategory,
                               actions: transcriptActions)
                // Keep the transcript full-height when the keyboard shows. The
                // flipped UIKit table reflows as its bounds change, so letting
                // SwiftUI shrink it frame-by-frame stutters; instead it stays
                // put and only the composer inset rides the keyboard.
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .overlay { loadingOverlay }
                .sheet(isPresented: $showShells) {
                    BackgroundShellsSheet(model: shells, theme: theme)
                }
        }
        // Composer + status bars ride the bottom safe-area inset: SwiftUI docks
        // them above the keyboard and the transcript ends at their top edge.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatBottomBar(viewModel: viewModel, status: viewModel.status, shells: shells)
        }
        .background(theme.background)
        .navigationTitle(session.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ChatTitleView(title: session.name, workdir: session.workdir)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 12) {
                    ChatActionsMenu(shells: shells,
                                    workdir: session.workdir,
                                    showThinking: $showThinking,
                                    showToolCalls: $showToolCalls,
                                    thinkingLevel: viewModel.thinkingLevel,
                                    thinkingLevels: ChatViewModel.thinkingLevels,
                                    onSetThinkingLevel: { viewModel.setThinkingLevel($0) },
                                    onRewind: { viewModel.requestRewind(entryId: nil) },
                                    onShowShells: { showShells = true })
                    ToolbarStatusControl(status: viewModel.status,
                                         connected: viewModel.connectionState == .connected,
                                         onAbort: { viewModel.abort() })
                }
            }
        }
        .task { await viewModel.start() }
        // §16 shells poll (10 s) + activity watch; idempotent per appear.
        .onAppear {
            shells.start(observing: viewModel.status)
            // Load this session's saved thinking / tool-call visibility.
            showThinking = UserDefaults.standard.bool(forKey: ChatViewModel.showThinkingKey(session.id))
            showToolCalls = UserDefaults.standard.bool(forKey: ChatViewModel.showToolCallsKey(session.id))
            viewModel.loadThinkingLevel()
        }
        // Persist per session + rebuild the transcript at once.
        .onChange(of: showThinking) { v in
            UserDefaults.standard.set(v, forKey: ChatViewModel.showThinkingKey(session.id))
            viewModel.commitNow()
        }
        .onChange(of: showToolCalls) { v in
            UserDefaults.standard.set(v, forKey: ChatViewModel.showToolCallsKey(session.id))
            viewModel.commitNow()
        }
        .onChange(of: scenePhase) { phase in
            // Only a real background transition suspends the network:
            // `.inactive` (control centre, app switcher peek, alerts) must not
            // drop the stream or disable sending.
            switch phase {
            case .background:
                viewModel.suspendNetwork()
                shells.stop()
            case .active:
                viewModel.resumeNetwork()
                shells.start(observing: viewModel.status)
            default:
                break
            }
        }
        .onDisappear {
            viewModel.stop()
            shells.teardown()
        }
        .alert(alertTitle, isPresented: alertBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? viewModel.infoMessage ?? "")
        }
        .sheet(item: $selectedText) { selection in
            SelectableTextSheet(text: selection.text, theme: theme,
                                fontSize: 17 * CGFloat(textScale))
        }
        .fullScreenCover(item: $openedImage) { target in
            FullImageView(target: target, images: viewModel.allImages, loader: viewModel.imageLoader)
        }
    }

    private var transcriptActions: TranscriptActions {
        let vm = viewModel
        let selection = $selectedText
        let opened = $openedImage
        return TranscriptActions(
            loadMore: { vm.loadMore() },
            nearBottomChanged: { vm.setViewportNearBottom($0) },
            cancelQueued: { vm.cancelQueued($0) },
            steerQueued: { vm.steerQueued($0) },
            discardOffline: { id in
                if let uuid = UUID(uuidString: id) { vm.discardOffline(uuid) }
            },
            rewind: { entryId in vm.requestRewind(entryId: entryId) },
            selectText: { text in selection.wrappedValue = SelectableText(text: text) },
            openImage: { entryId, index in opened.wrappedValue = FullImageTarget(entryId: entryId, index: index) }
        )
    }

    /// Small centered spinner only while there is no data yet; retry UI on
    /// failure; nothing at all once rows exist (no opaque cover).
    @ViewBuilder
    private var loadingOverlay: some View {
        if viewModel.transcriptIsEmpty {
            switch viewModel.loadPhase {
            case .loading:
                ProgressView()
                    .accessibilityLabel("Loading conversation")
            case .failed(let message):
                VStack(spacing: 10) {
                    Text("Couldn't load the conversation")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(theme.text)
                    Text(message)
                        .font(.caption)
                        .foregroundColor(theme.secondaryText)
                        .multilineTextAlignment(.center)
                    Button("Retry") { viewModel.retryLoad() }
                        .font(.footnote.weight(.semibold))
                }
                .padding(24)
            case .loaded:
                Text("No messages yet")
                    .font(.footnote)
                    .foregroundColor(theme.secondaryText)
            }
        }
    }

    private var alertTitle: String {
        viewModel.errorMessage != nil ? "Error" : "Remote Pi"
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { viewModel.errorMessage != nil || viewModel.infoMessage != nil },
            set: { presented in
                if !presented {
                    viewModel.errorMessage = nil
                    viewModel.infoMessage = nil
                }
            }
        )
    }
}

// MARK: - Transcript area

/// The UIKit transcript (incl. the inline question card as its newest row).
/// Shared by `ChatView` and tests.
struct ChatTranscriptArea: View {
    @ObservedObject var viewModel: ChatViewModel
    let theme: AppTheme
    let textScale: Double
    let contentSize: UIContentSizeCategory
    let actions: TranscriptActions

    var body: some View {
        TranscriptView(viewModel: viewModel,
                       theme: theme,
                       textScale: textScale,
                       contentSize: contentSize,
                       actions: actions)
    }
}

// MARK: - Bottom bar (status banner, stats, composer)

/// The pending question is NOT shown here: it is an inline transcript row
/// (`QuestionCell`), so the composer stays fully usable while it waits.
struct ChatBottomBar: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var status: ChatLiveStatus
    /// Contract §16 (nil = no Background button / notices).
    let shells: BackgroundShellsModel?
    @Environment(\.theme) private var theme

    init(viewModel: ChatViewModel, status: ChatLiveStatus, shells: BackgroundShellsModel? = nil) {
        _viewModel = ObservedObject(wrappedValue: viewModel)
        _status = ObservedObject(wrappedValue: status)
        self.shells = shells
    }

    /// The Background (Ctrl+B) button shows only while the agent runs bash.
    private var backgroundModel: BackgroundShellsModel? {
        BackgroundBashRule.isVisible(kind: status.activityKind, tool: status.activityTool) ? shells : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if let shells {
                BackgroundNoticeBanner(model: shells)
            }
            if let work = status.workingText {
                WorkingBanner(text: work, kind: status.activityKind, since: status.activitySince,
                              background: backgroundModel)
            }
            ChatStatsStrip(viewModel: viewModel, status: status)
            ComposerView(prefill: $viewModel.composerPrefill) { text, images, files in
                viewModel.send(text, images: images, files: files)
            }
        }
    }
}

/// Session strip: the current model as a tappable chip (contract §11; always
/// shown so the picker is reachable before any stats exist) + pi 0.85 stats
/// (context %, tokens, cost) + live tok/s while the model streams output.
struct ChatStatsStrip: View {
    @ObservedObject var viewModel: ChatViewModel
    @ObservedObject var status: ChatLiveStatus
    @Environment(\.theme) private var theme
    @State private var showModelPicker = false

    /// One stats cell: fixed-width icon + monospaced value, so every cell lines
    /// up on the same baseline and the row does not jitter as numbers change.
    @ViewBuilder
    private func statItem(icon: String, text: String, color: Color, a11y: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.caption2)
                .imageScale(.medium)
                .symbolRenderingMode(.monochrome)
                .frame(width: 13)
            Text(text)
                .font(.caption2.monospacedDigit())
        }
        .foregroundColor(color)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11y)
    }

    /// Compact large counts: 1_500_000 → "1.5M", 850 → "850", 2_000_000_000 →
    /// "2B". Keeps the strip narrow and width-stable across magnitudes.
    static func compactCount(_ n: Int) -> String {
        let fmt = { (v: Double, suffix: String) -> String in
            let s = String(format: "%.1f", v)
            return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + suffix
        }
        switch n {
        case 1_000_000_000...: return fmt(Double(n) / 1_000_000_000, "B")
        case 1_000_000...:     return fmt(Double(n) / 1_000_000, "M")
        case 10_000...:        return fmt(Double(n) / 1_000, "K")
        default:               return "\(n)"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ModelChip(name: ModelPicker.displayName(current: viewModel.currentModel,
                                                    models: viewModel.availableModels)) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showModelPicker = true
            }
            if let pct = status.stats?.contextPercent {
                // circle.lefthalf.filled (iOS 15+) as a fill meter; gauge.circle
                // is iOS 16+ and rendered blank on the 15.0 deployment target.
                statItem(icon: "circle.lefthalf.filled", text: "\(Int(pct))%",
                         color: pct > 90 ? .red : pct > 70 ? .orange : theme.secondaryText,
                         a11y: "Context \(Int(pct)) percent used")
            }
            if let tokens = status.stats?.totalTokens, tokens > 0 {
                statItem(icon: "number.circle", text: ChatStatsStrip.compactCount(tokens),
                         color: theme.secondaryText,
                         a11y: "\(tokens.formatted()) tokens used")
            }
            if let cost = status.stats?.cost, cost > 0 {
                statItem(icon: "dollarsign.circle", text: String(format: "%.2f", cost),
                         color: theme.secondaryText,
                         a11y: String(format: "Cost %.2f dollars", cost))
            }
            if let tps = status.tokensPerSecond, tps > 0 {
                statItem(icon: "bolt.circle", text: "\(tps)/s",
                         color: theme.secondaryText,
                         a11y: "\(tps) tokens per second")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet(viewModel: viewModel, status: viewModel.status, theme: theme)
        }
    }
}

/// Compact capsule naming the current model; truncates before the stats do.
struct ModelChip: View {
    let name: String?
    let action: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.caption2.weight(.semibold))
                Text(name ?? "Model")
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundColor(theme.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(theme.accent.opacity(0.12))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name.map { "Model: \($0)" } ?? "Choose model")
        .accessibilityHint("Opens the model picker")
    }
}

/// Stop button while the agent works, otherwise the connection dot.
struct ToolbarStatusControl: View {
    @ObservedObject var status: ChatLiveStatus
    let connected: Bool
    let onAbort: () -> Void

    var body: some View {
        if status.isBusy {
            Button(action: onAbort) {
                Image(systemName: "stop.circle")
                    .foregroundColor(.red)
            }
            .accessibilityLabel("Stop the agent")
        } else {
            Circle()
                .fill(connected ? Color.green : Color.orange)
                .frame(width: 10, height: 10)
                .accessibilityLabel(connected ? "Connected" : "Connecting")
        }
    }
}

/// "Running in host terminal" banner. Driven by contract-v2
/// `agent_status.owner` when available, plus a slow (30s), equality-gated
/// session poll for v1 servers — it re-renders only itself.
struct HostOwnershipBanner: View {
    @ObservedObject var status: ChatLiveStatus
    let client: APIClient
    let sessionId: String
    @Environment(\.theme) private var theme
    @State private var live: Bool
    @State private var pid: Int?

    init(status: ChatLiveStatus, client: APIClient, sessionId: String, initialLive: Bool, initialPid: Int?) {
        _status = ObservedObject(wrappedValue: status)
        self.client = client
        self.sessionId = sessionId
        _live = State(initialValue: initialLive)
        _pid = State(initialValue: initialPid)
    }

    var body: some View {
        VStack(spacing: 0) {
            if live || status.hostOwned {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                    Text("Running in host terminal — external pi process\(pid.map { " (pid \($0))" } ?? "")")
                        .font(.caption2)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(theme.accent.opacity(0.15))
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
        .task {
            while !Task.isCancelled {
                if let summary = try? await client.fetchSession(sessionId) {
                    let isLive = summary.live == true
                    if live != isLive { live = isLive }
                    if pid != summary.livePid { pid = summary.livePid }
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }
}

/// Working/activity banner (contract §7). Re-renders only on label / kind /
/// transition changes; the elapsed counter ticks inside its own
/// `TimelineView`, so nothing else in the bar re-renders every second.
struct WorkingBanner: View {
    let text: String
    let kind: AgentActivity.Kind?
    let since: Date?
    /// Contract §16: shows the "Background" (Ctrl+B) button when set.
    let background: BackgroundShellsModel?
    @Environment(\.theme) private var theme

    init(text: String, kind: AgentActivity.Kind?, since: Date?, background: BackgroundShellsModel? = nil) {
        self.text = text
        self.kind = kind
        self.since = since
        self.background = background
    }

    var body: some View {
        HStack(spacing: 8) {
            if let symbol = symbolName {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(theme.accent)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(theme.accent)
            }
            Text(text)
                .font(.caption)
                .foregroundColor(theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            if let since {
                ElapsedLabel(since: since)
            }
            Spacer(minLength: 0)
            if let background {
                BackgroundBashButton(model: background)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, background == nil ? 6 : 4)
        .background(theme.accent.opacity(0.10))
        .accessibilityElement(children: background == nil ? .combine : .contain)
    }

    /// Spinner for plain "working"/optimistic states, a symbol otherwise.
    private var symbolName: String? {
        guard let kind, kind != .waiting else { return nil }
        return AgentActivity(kind: kind).symbolName
    }
}

/// "· 12s" / "· 1m 05s" since the activity started (hidden below 3s).
struct ElapsedLabel: View {
    let since: Date
    @Environment(\.theme) private var theme

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            Text(ElapsedFormatter.label(context.date.timeIntervalSince(since)) ?? "")
                .font(.caption.monospacedDigit())
                .foregroundColor(theme.secondaryText)
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityHidden(true)
    }
}

/// Ask-user-question card (contract §8), shown INLINE as the newest
/// transcript row (hosted by `QuestionCell`): single/multi select, option
/// descriptions and previews, optional typed answer, Submit / "Chat about
/// this" / Cancel. It renders at its natural height and scrolls with the
/// conversation (no inner scroll view, no height cap).
///
/// Its height must NOT depend on interactive state (the table uses exact,
/// precomputed row heights and reloading the row would drop the text
/// field's focus): the typed-answer fields stay single-line, selection
/// glyphs have a fixed frame, and errors surface as alerts, not inline text.
struct QuestionCardView: View {
    @ObservedObject var viewModel: ChatViewModel
    let question: AgentQuestion
    @Environment(\.theme) private var theme
    /// Selection glyph box (scales with Dynamic Type, never with selection).
    @ScaledMetric(relativeTo: .body) private var glyphSize: CGFloat = 20

    private var isComplete: Bool {
        ChatViewModel.isComplete(question, selections: viewModel.questionSelections,
                                 text: viewModel.questionText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Array(question.items.enumerated()), id: \.element.id) { position, item in
                    section(item, position: position)
                }
            }
            .padding(.vertical, 2)
            footer
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(theme.secondaryBackground))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(theme.accent.opacity(0.35), lineWidth: 1))
        .padding(.horizontal, TranscriptMetrics.hPad)
        .padding(.vertical, TranscriptMetrics.vPad)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "questionmark.circle")
                .accessibilityHidden(true)
            Text(question.items.count > 1 ? "Agent question · \(question.items.count) questions" : "Agent question")
                .font(.caption.weight(.semibold))
            Spacer()
            Button {
                viewModel.cancelQuestionAction()
            } label: {
                Text("Cancel").font(.caption)
            }
            .accessibilityLabel("Decline the question")
        }
        .foregroundColor(theme.accent)
    }

    private func section(_ item: AgentQuestion.Item, position: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if question.items.count > 1 || !item.header.isEmpty {
                HStack(spacing: 6) {
                    if question.items.count > 1 {
                        Text("QUESTION \(position + 1) OF \(question.items.count)")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(theme.secondaryText)
                    }
                    if !item.header.isEmpty {
                        Text(item.header.uppercased())
                            .font(.caption2.weight(.bold))
                            .foregroundColor(theme.accent)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Text(item.question)
                .font(.subheadline)
                .foregroundColor(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(item.options) { option in
                optionRow(item: item, option: option)
            }
            TextField(placeholder(for: item), text: typedBinding(for: item))
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.background)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityLabel(item.multiSelect ? "Note for question \(position + 1)"
                                                     : "Typed answer for question \(position + 1)")
        }
    }

    private func placeholder(for item: AgentQuestion.Item) -> String {
        if item.multiSelect { return "Add a note (optional)…" }
        return item.options.isEmpty ? "Type your answer…" : "Or type your own answer…"
    }

    /// Single-select: typing replaces the picked option (sent as `custom`);
    /// multi-select: typed text is a note on the selection.
    private func typedBinding(for item: AgentQuestion.Item) -> Binding<String> {
        let vm = viewModel
        return Binding(
            get: { vm.questionText[item.index] ?? "" },
            set: { newValue in
                vm.questionText[item.index] = newValue
                if !item.multiSelect, newValue.hasVisibleCharacters,
                   !(vm.questionSelections[item.index] ?? []).isEmpty {
                    vm.questionSelections[item.index] = []
                }
            })
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                viewModel.chatAboutQuestionAction()
            } label: {
                Text("Chat about this")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(theme.secondaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(theme.background)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .accessibilityHint("Skips the questions so you can reply in the chat")
            Button {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                viewModel.submitQuestionAction()
            } label: {
                Text("Submit")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(theme.accent.opacity(isComplete ? 0.18 : 0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .disabled(!isComplete)
            .accessibilityLabel("Submit answers")
            .accessibilityHint(isComplete ? "Sends your answers to the agent" : "Answer every question first")
        }
    }

    private func optionRow(item: AgentQuestion.Item, option: AgentQuestion.Option) -> some View {
        let isSelected = (viewModel.questionSelections[item.index] ?? []).contains(option.label)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                var current = viewModel.questionSelections[item.index] ?? []
                if item.multiSelect {
                    if current.contains(option.label) { current.remove(option.label) }
                    else { current.insert(option.label) }
                } else {
                    current = [option.label]
                    viewModel.questionText[item.index] = ""
                }
                viewModel.questionSelections[item.index] = current
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isSelected
                          ? (item.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                          : (item.multiSelect ? "square" : "circle"))
                        .foregroundColor(isSelected ? theme.accent : theme.secondaryText)
                        // Fixed glyph box: selecting never changes the
                        // card's height (the row height is precomputed).
                        .frame(width: glyphSize, height: glyphSize)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.label)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(theme.text)
                        if !option.description.isEmpty {
                            Text(option.description)
                                .font(.caption2)
                                .foregroundColor(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(option.description.isEmpty ? option.label : "\(option.label). \(option.description)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint(item.multiSelect ? "Toggles this option" : "Selects this option")
            if let preview = option.preview {
                QuestionPreviewBlock(text: preview)
                    .padding(.leading, 26)
            }
        }
    }
}

/// Option `preview` (contract §8): monospaced, horizontally scrollable for
/// wide ASCII art, at most `maxHeight` tall with its own vertical scroll.
struct QuestionPreviewBlock: View {
    let text: String
    @Environment(\.theme) private var theme

    static let maxHeight: CGFloat = 180

    /// Natural height of the text in the caption2 monospaced font.
    private var naturalHeight: CGFloat {
        let size = UIFont.preferredFont(forTextStyle: .caption2).pointSize
        let lineHeight = ceil(UIFont.monospacedSystemFont(ofSize: size, weight: .regular).lineHeight) + 1
        let lines = Self.displayText(text).reduce(into: 1) { count, ch in if ch == "\n" { count += 1 } }
        return CGFloat(lines) * lineHeight + 16
    }

    /// Previews are markdown; a block that is one fenced code block shows
    /// just its code (no ``` fence lines).
    static func displayText(_ raw: String) -> String {
        var lines = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n")
        guard lines.count >= 2,
              lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true,
              lines.last?.trimmingCharacters(in: .whitespaces) == "```" else { return raw }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n")
    }

    var body: some View {
        // A two-axis ScrollView centres content smaller than itself; pin it
        // to the top-leading corner via a min-size frame.
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                Text(Self.displayText(text))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(theme.text)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(8)
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
            }
        }
        .frame(height: min(Self.maxHeight, naturalHeight))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview")
        .accessibilityValue(text)
    }
}

/// Composer: the draft lives in LOCAL state, so typing re-renders only this
/// view (never the chat screen or the transcript).
private enum ComposerPicker: Identifiable {
    case camera, library, imageFiles, anyFiles
    var id: Int { hashValue }
}

struct ComposerView: View {
    let onSend: (String, [ImageAttachment], [FileAttachment]) -> Void
    @Binding var prefill: String?
    @State private var text = ""
    @State private var attachments: [ImageAttachment] = []
    @State private var fileAttachments: [FileAttachment] = []
    @State private var fileError: String?
    @State private var activePicker: ComposerPicker?
    @Environment(\.theme) private var theme

    init(prefill: Binding<String?>, onSend: @escaping (String, [ImageAttachment], [FileAttachment]) -> Void) {
        self._prefill = prefill
        self.onSend = onSend
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty || !fileAttachments.isEmpty
    }

    private var cameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    private func submit() {
        let draft = text
        let imgs = attachments
        let files = fileAttachments
        text = ""
        attachments = []
        fileAttachments = []
        onSend(draft, imgs, files)
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if !attachments.isEmpty {
                attachmentStrip
            }
            if !fileAttachments.isEmpty {
                fileStrip
            }
            HStack(alignment: .center, spacing: 10) {
                attachMenu

                TextField("Message…", text: $text)
                    .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
                    .padding(.horizontal, 12)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .accessibilityLabel("Message")

                Button {
                    submit()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .frame(width: 32, height: 36)
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .frame(height: 52)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(theme.secondaryBackground)
        .onChange(of: prefill) { newValue in
            // §18: a rewind drops the rewound message back into the composer.
            guard let newValue, !newValue.isEmpty else { return }
            text = newValue
            prefill = nil
        }
        .sheet(item: $activePicker) { picker in
            switch picker {
            case .camera:
                SystemImagePicker(sourceType: .camera) { attachments.append($0) }
                    .ignoresSafeArea()
            case .library:
                SystemImagePicker(sourceType: .photoLibrary) { attachments.append($0) }
                    .ignoresSafeArea()
            case .imageFiles:
                ImageDocumentPicker { attachments.append(contentsOf: $0) }
                    .ignoresSafeArea()
            case .anyFiles:
                AnyDocumentPicker(onPick: { fileAttachments.append(contentsOf: $0) },
                                  onFail: { fileError = $0 })
                    .ignoresSafeArea()
            }
        }
        .alert("Couldn't attach file", isPresented: Binding(get: { fileError != nil },
                                                            set: { if !$0 { fileError = nil } })) {
            Button("OK", role: .cancel) { fileError = nil }
        } message: {
            Text(fileError ?? "")
        }
    }

    private var attachMenu: some View {
        Menu {
            if cameraAvailable {
                Button { activePicker = .camera } label: { Label("Camera", systemImage: "camera") }
            }
            Button { activePicker = .library } label: { Label("Photo Library", systemImage: "photo") }
            Button { activePicker = .imageFiles } label: { Label("Image Files", systemImage: "photo.on.rectangle") }
            Button { activePicker = .anyFiles } label: { Label("Files", systemImage: "folder") }
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 30))
                .foregroundColor(theme.accent)
                .frame(width: 32, height: 36)
        }
        .accessibilityLabel("Add attachment")
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { att in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: att.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Button {
                            attachments.removeAll { $0.id == att.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .offset(x: 5, y: -5)
                        .accessibilityLabel("Remove image")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private var fileStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(fileAttachments) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "doc")
                            .font(.caption)
                            .foregroundColor(theme.secondaryText)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.name)
                                .font(.caption2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(file.sizeLabel)
                                .font(.caption2)
                                .foregroundColor(theme.secondaryText)
                        }
                        Button {
                            fileAttachments.removeAll { $0.id == file.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.white, .black.opacity(0.5))
                        }
                        .accessibilityLabel("Remove file \(file.name)")
                    }
                    .frame(maxWidth: 180)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }
}

// MARK: - Select Text sheet

struct SelectableText: Identifiable {
    let id = UUID()
    let text: String
}

/// Full-text sheet with native selection (the transcript rows themselves
/// carry no competing gestures).
struct SelectableTextSheet: View {
    let text: String
    let theme: AppTheme
    let fontSize: CGFloat
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            SelectableTextView(text: text, fontSize: fontSize,
                               textColor: UIColor(theme.text),
                               background: UIColor(theme.background))
                .ignoresSafeArea(.container, edges: .bottom)
                .navigationTitle("Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(theme.scheme)
    }
}

struct SelectableTextView: UIViewRepresentable {
    let text: String
    let fontSize: CGFloat
    let textColor: UIColor
    let background: UIColor

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.dataDetectorTypes = [.link]
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 32, right: 12)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: fontSize))
        view.textColor = textColor
        view.backgroundColor = background
    }
}

// MARK: - Dynamic Type bridge

extension DynamicTypeSize {
    /// SwiftUI → UIKit content size category (iOS 15-safe manual mapping).
    var uiContentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }
}

/// Navigation-bar title: session name + its working folder (contract §12),
/// so the chat screen shows where the agent runs (same path as the session
/// list row, middle-truncated).
struct ChatTitleView: View {
    let title: String
    let workdir: String?
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.headline)
                .foregroundColor(theme.text)
                .lineLimit(1)
            if let workdir, !workdir.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "folder")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(workdir)
                        .font(.system(.caption2, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundColor(theme.secondaryText)
            }
        }
        .frame(maxWidth: 240)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isHeader)
    }

    private var accessibilityText: String {
        guard let workdir, !workdir.isEmpty else { return title }
        return "\(title), folder \(workdir)"
    }
}
