import SwiftUI

/// Session list for one connected server — create, resume, delete, navigate to chat.
@MainActor
struct SessionListView: View {
    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()
    let server: ServerConfig
    @Environment(\.theme) private var theme

    @State private var sessions: [SessionSummary] = []
    @State private var searchText = ""
    @State private var loading = false
    @State private var hasMore = true
    @State private var isLoadingMore = false
    @State private var showNewSession = false
    /// Created in the sheet; opened once the sheet has finished dismissing
    /// (pushing under a dismissing sheet is unreliable on iOS 15).
    @State private var createdSession: SessionSummary?
    @State private var errorMessage: String?
    @State private var serverInfo: ServerInfo?
    @State private var openSession: SessionSummary?
    @State private var loadGeneration = 0
    /// Session being renamed + the editable name buffer.
    @State private var renameTarget: SessionSummary?
    @State private var renameText = ""
    @ObservedObject private var deepLinks = DeepLinkRouter.shared

    private var client: APIClient {
        APIClient(baseURL: server.url ?? URL(string: "http://localhost")!, token: server.token)
    }

    private var filteredSessions: [SessionSummary] {
        guard !searchText.isEmpty else { return sessions }
        return sessions.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || ($0.workdir ?? "").localizedCaseInsensitiveContains(searchText)
                || ($0.model ?? "").localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(serverInfo?.name ?? server.name)
                            .font(.headline)
                        Text(statusLine)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Circle()
                        .fill(serverOnline ? Color.green : Color.red)
                        .frame(width: 10, height: 10)
                }
            }

            Section("Sessions") {
                if sessions.isEmpty {
                    Text("No sessions yet — tap + to start one.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else if filteredSessions.isEmpty {
                    Text("No sessions match \"\(searchText)\"")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(Array(filteredSessions.enumerated()), id: \.element.id) { index, session in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(session.name)
                                    .font(.body)
                                    .lineLimit(1)
                                if session.source == "pi" {
                                    Text("pi")
                                        .font(.system(size: 10, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.blue.opacity(0.18))
                                        .foregroundColor(.blue)
                                        .clipShape(Capsule())
                                }
                            }
                            if let workdir = session.workdir {
                                Text(workdir)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            HStack(spacing: 6) {
                                if session.writing == true {
                                    Label("ACTIVE NOW", systemImage: "dot.radiowaves.left.and.right")
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(.green)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .layoutPriority(2)
                                } else if session.live == true {
                                    Label("HOST", systemImage: "terminal")
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(theme.accent)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                } else {
                                    Text(session.running ? "running" : "stopped")
                                        .font(.caption2)
                                        .foregroundColor(session.running ? .green : .secondary)
                                        .lineLimit(1)
                                    if session.active == true {
                                        Text("· recent")
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                    }
                                }
                                if let model = session.model {
                                    Text("· \(model)")
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                Text("· \(session.messageCount) msgs")
                                    .lineLimit(1)
                                Text("· \(Self.relativeTime(session.lastMessageAt ?? session.lastActivityAt))")
                                    .lineLimit(1)
                            }
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        }
                        Spacer()
                        if session.busy {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(6)
                    .background(session.writing == true ? theme.terminalText.opacity(0.08) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onAppear {
                        // Prefetch the next page before hitting the very bottom.
                        if index >= filteredSessions.count - 3 {
                            Task { await loadMore() }
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openSession = session }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            delete(session)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            renameText = session.name
                            renameTarget = session
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                }
                if hasMore && searchText.isEmpty {
                    HStack {
                        Spacer()
                        if isLoadingMore {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("scroll for more")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                    .onAppear {
                        Task { await loadMore() }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search sessions")
        .refreshable { await load() }
        .task { await load() }
        .task {
            // Live badge refresh: keep the "● working" indicator current.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { break }
                await loadQuiet()
            }
        }
        .navigationTitle("Sessions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showNewSession = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New session")
            }
        }
        .sheet(isPresented: $showNewSession, onDismiss: { openCreatedSession() }) {
            NewSessionSheet(model: NewSessionModel(api: client, memory: WorkdirMemory(serverKey: server.id)),
                            theme: theme) { session in
                createdSession = session
                showNewSession = false
            }
        }
        .background(
            NavigationLink(destination: Group {
                if let session = openSession {
                    ChatView(server: server, session: session)
                }
            }, isActive: Binding(
                get: { openSession != nil },
                set: { if !$0 { openSession = nil } }
            )) {
                EmptyView()
            }
        )
        .onReceive(deepLinks.$openRequest) { request in
            guard let request, request.serverId == server.id else { return }
            // Deferred: `$openRequest` fires in willSet (see ServerListView).
            Task { @MainActor in openDeepLink(request) }
        }
        .alert("Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("Rename session", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Save") { if let s = renameTarget { rename(s, to: renameText) } }
        }
    }

    private func rename(_ session: SessionSummary, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !name.isEmpty, name != session.name else { return }
        Task {
            do {
                let updated = try await client.renameSession(session.id, name: name)
                if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                    sessions[i] = updated
                }
            } catch {
                if case APIError.http(409, _, _) = error {
                    errorMessage = "Host Pi owns '\(session.name)' — stop it in the terminal to rename."
                } else {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private var serverOnline: Bool {
        serverInfo != nil
    }

    private var statusLine: String {
        var parts: [String] = []
        if let pi = serverInfo?.piVersion { parts.append("pi \(pi)") }
        parts.append("\(server.baseURL)")
        return parts.joined(separator: " · ")
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        defer { loading = false }
        do {
            let info = try await client.fetchServerInfo()
            let page = try await client.listSessions(limit: 50)
            guard generation == loadGeneration else { return }
            serverInfo = info
            sessions = page.sessions
            hasMore = page.hasMore
        } catch is CancellationError {
            // View refreshed away — not an error.
        } catch {
            guard generation == loadGeneration else { return }
            serverInfo = nil
            errorMessage = error.localizedDescription
        }
    }

    /// Infinite scroll: fetch the next older page at the bottom of the list.
    private func loadMore() async {
        guard hasMore, !isLoadingMore,
              let oldest = sessions.compactMap({ $0.lastMessageAt ?? $0.lastActivityAt }).min() else { return }
        let generation = loadGeneration
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await client.listSessions(limit: 50, before: oldest)
            guard generation == loadGeneration else { return }
            let known = Set(sessions.map { $0.id })
            let fresh = page.sessions.filter { !known.contains($0.id) }
            guard !fresh.isEmpty else {
                hasMore = page.hasMore
                return
            }
            sessions.append(contentsOf: fresh)
            hasMore = page.hasMore
        } catch {
            // transient — retry on next scroll
        }
    }

    /// 5s refresh merges the newest page without collapsing the pagination.
    private func loadQuiet() async {
        let generation = loadGeneration
        do {
            let info = try await client.fetchServerInfo()
            let page = try await client.listSessions(limit: 50)
            guard generation == loadGeneration else { return }
            serverInfo = info
            let refreshStartedAt = Date()
            if !page.hasMore {
                // Complete list — the server is authoritative. REPLACE so
                // sessions the server no longer knows about (re-keyed to a
                // canonical id, deleted elsewhere) disappear instead of
                // lingering as ghost duplicates. Locally inserted rows newer
                // than this refresh are preserved against the race where the
                // server page was built just before they landed.
                var merged = page.sessions
                let serverIds = Set(merged.map(\.id))
                for local in sessions where !serverIds.contains(local.id) {
                    let created = Date(timeIntervalSince1970: TimeInterval(local.createdAt) / 1000)
                    if created > refreshStartedAt { merged.append(local) }
                }
                sessions = merged.sorted { ($0.lastMessageAt ?? $0.lastActivityAt) > ($1.lastMessageAt ?? $1.lastActivityAt) }
                hasMore = false
            } else {
                var merged = sessions
                var byId = Dictionary(uniqueKeysWithValues: merged.map { ($0.id, $0) })
                for s in page.sessions {
                    byId[s.id] = s
                }
                let result = byId.values.sorted { ($0.lastMessageAt ?? $0.lastActivityAt) > ($1.lastMessageAt ?? $1.lastActivityAt) }
                // never shrink loaded pages
                sessions = result.count < sessions.count ? sessions : result
                hasMore = true
            }
        } catch {
            // keep showing the last good list, but clear stale connectivity.
            if generation == loadGeneration { serverInfo = nil }
        }
    }

    /// After the new-session sheet closes: insert the created session and
    /// open it — the same as the old inline create did.
    private func openCreatedSession() {
        guard let session = createdSession else { return }
        createdSession = nil
        // An idempotent retry can hand back a session the list already has.
        sessions.removeAll { $0.id == session.id }
        sessions.insert(session, at: 0)
        openSession = session
    }

    /// `remotepi://session/<id>` resolved by ServerListView for this server:
    /// push its chat (replacing another open chat). Short delays let a push
    /// of this list / a pop of the old chat finish — iOS 15 drops a
    /// NavigationLink activation that lands mid-transition.
    private func openDeepLink(_ request: DeepLinkRouter.OpenRequest) {
        guard deepLinks.openRequest?.id == request.id else { return }  // already handled
        deepLinks.openRequest = nil
        showNewSession = false
        errorMessage = nil
        let session = request.session
        if openSession?.id == session.id { return }
        let hadChat = openSession != nil
        openSession = nil
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: hadChat ? 650_000_000 : 450_000_000)
            openSession = session
        }
    }

    private func delete(_ session: SessionSummary, force: Bool = false) {
        Task {
            do {
                try await client.deleteSession(session.id, purge: true, force: force)
                await SessionHistoryCache.shared.purge(sessionId: session.id)
                withAnimation {
                    sessions.removeAll { $0.id == session.id }
                }
            } catch {
                if case APIError.http(409, _, "session_live") = error, !force {
                    // Host owns it — confirm force delete
                    errorMessage = "Host Pi owns '\(session.name)'. Swipe again to force delete, or stop host Pi first."
                    // One-tap force retry: if user taps delete again quickly, force will be true via UI
                    // For now auto-retry with force after showing message
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    // Auto force on second attempt if still present
                    if sessions.contains(where: { $0.id == session.id }) {
                        do {
                            try await client.deleteSession(session.id, purge: true, force: true)
                            withAnimation { sessions.removeAll { $0.id == session.id } }
                            errorMessage = nil
                        } catch is CancellationError {
                            // Delete abandoned — not an error.
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                } else if isCancellation(error) {
                    // Delete abandoned — not an error.
                } else {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError
    }

    /// "2m ago" for recent, date for old.
    private static func relativeTime(_ ms: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let now = Date()
        let delta = now.timeIntervalSince(date)
        if delta < 60 { return "just now" }
        if delta < 3600 { return "\(Int(delta / 60))m ago" }
        if delta < 86400 { return "\(Int(delta / 3600))h ago" }
        if delta < 7 * 86400 { return "\(Int(delta / 86400))d ago" }
        return Self.shortDateFormatter.string(from: date)
    }
}
