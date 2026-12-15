import SwiftUI
import QuickLook

struct SavedLinkDraft {
    struct Form: Identifiable {
        let id = UUID()
        let account: CaptureInbox.Account?
    }

    var form: Form?
    var address = ""
    var error: String?
    private var sessionScope: String?

    mutating func open(account: CaptureInbox.Account?, scope: String?) {
        if scope != sessionScope { address = "" }
        sessionScope = scope
        error = nil
        form = Form(account: account)
    }

    mutating func edit(_ address: String, in presented: Form, scope: String?) {
        guard form?.id == presented.id, scope == sessionScope else { return }
        self.address = address
    }

    mutating func save(_ presented: Form, scope: String?, inbox: CaptureInbox = .shared) -> Bool {
        guard form?.id == presented.id, scope == sessionScope else { return false }
        do {
            guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw CaptureInbox.InboxError.invalidURL
            }
            try inbox.save(url: url, reviewedBy: presented.account)
            self = SavedLinkDraft()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

struct SavedView: View {
    @EnvironmentObject private var auth: AuthController
    @Environment(\.scenePhase) private var scenePhase
    @Binding var showingVoice: Bool
    @Binding var openEpisode: Episode?
    @ObservedObject private var model = SavedLibrary.shared
    @ObservedObject private var player = PlaybackCoordinator.shared
    @State private var finished = false
    @State private var query = ""
    @State private var draft = SavedLinkDraft()
    @State private var deletingPDF: SavedPDFActions.DeletionReview?
    @StateObject private var pdfActions = SavedPDFActions()
    @State private var importingPDF = false
    @StateObject private var pdfAccess = SavedPDFAccess()
    @State private var replacing: SavedLibrary.TextReplacement?

    private var visible: [Episode] {
        model.episodes.filter {
            ($0.completed == true) == finished
                && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                    || ($0.link?.host?.localizedCaseInsensitiveContains(query) ?? false))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                OfflineSyncNotice()
                PendingLibraryChanges()
                Picker("Saved articles", selection: $finished) {
                    Text("To read").tag(false)
                    Text("Finished").tag(true)
                }.pickerStyle(.segmented).listRowSeparator(.hidden)
                if model.waitingForNetwork || !model.queued.isEmpty {
                    Label(model.queued.isEmpty ? "Offline" : "Changes waiting to sync", systemImage: "icloud.slash")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error = model.error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Button("Retry saving") { Task { await pdfAccess.refresh(); await model.load() } }
                            .disabled(model.loading)
                    }
                }
                if !finished {
                    ForEach(model.pendingPDFs) { pdf in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(pdf.filename.isEmpty ? "PDF document" : pdf.filename)
                            Text("PDF saved on this device · Waiting to upload").font(.caption).foregroundStyle(.secondary)
                            Button("Retry upload") { Task { await model.load() } }.disabled(model.loading)
                        }
                    }
                    ForEach(model.pending) { capture in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(capture.displayTitle)
                            Text("Saved on this device · Waiting to sync").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contextMenu {
                            Button("Remove saved link", role: .destructive) {
                                Task { await model.remove(capture) }
                            }
                        }
                    }
                }
                ForEach(visible) { episode in
                    VStack(alignment: .leading, spacing: 6) {
                        EpisodeRow(
                            episode: episode, progress: player.listeningProgress(for: episode),
                            player: player,
                            isSavedList: true
                        )
                        .contentShape(Rectangle()).onTapGesture { openEpisode = episode }
                        if (episode.hasText == true || episode.contentID != nil),
                            model.availability(episode) != .available
                        {
                            Text(model.availability(episode).label)
                                .font(.caption).foregroundStyle(.secondary)
                            if model.availability(episode) != .downloading {
                                Button("Retry download") { Task { await model.download(episode) } }
                                    .accessibilityLabel("Retry download: \(episode.title)")
                            }
                        }
                        if let error = episode.captureError {
                            Text(error).font(.caption).foregroundStyle(.secondary)
                            HStack {
                                if !episode.preparingPDF { Button("Retry") { Task { await model.retry(episode) } } }
                                if let url = episode.link {
                                    Link("Open original", destination: url)
                                }
                            }.font(.footnote).buttonStyle(.borderless)
                        }
                    }
                    .episodeFilingActions(for: episode, allowsDismissal: true) { filing in
                        Task { await model.file(filing, episode: episode) }
                    }
                    .contextMenu {
                        if let documentID = episode.documentID {
                            if episode.link == nil {
                                Button("View original PDF") { pdfActions.open(documentID) }
                            }
                            Button("Delete PDF", role: .destructive) { deletingPDF = pdfActions.reviewDeletion(documentID) }
                        }
                        if episode.audioURL == nil, episode.link != nil, episode.documentID == nil {
                            Button("Replace saved text", systemImage: "arrow.clockwise") {
                                replacing = model.reviewReplacement(episode)
                            }.disabled(model.loading || model.replacing)
                        }
                        ForEach(
                            EpisodeFiling.available(for: episode, allowsDismissal: false),
                            id: \.self
                        ) { filing in
                            Button {
                                Task { await model.file(filing, episode: episode) }
                            } label: {
                                Label(filing.actionTitle(for: episode), systemImage: filing.systemImage)
                            }
                        }
                        Button("Dismiss from Saved", role: .destructive) {
                            Task { await model.remove(episode) }
                        }
                    }
                }
                // Keep the empty state visible while refreshing an empty library.
                if visible.isEmpty && model.pending.isEmpty && model.pendingPDFs.isEmpty {
                    ContentUnavailableView(
                        "Nothing here yet", systemImage: "bookmark",
                        description: Text(
                            finished
                                ? "Articles you finish stay here."
                                : "Share a web page to Magpie, or add a link above."))
                }
            }
            .listStyle(.plain)
            .navigationTitle("Saved")
            .toolbarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search saved articles")
            .confirmationDialog(
                "Replace saved text?",
                isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }),
                titleVisibility: .visible,
                presenting: replacing
            ) { review in
                Button("Replace saved text") { Task { await model.replace(review) } }
                Button("Cancel", role: .cancel) { model.cancelReplacement(review) }
            } message: { _ in
                Text("Download a fresh copy from the original link. If the text changes, listening starts from the beginning. If it fails, your current copy is kept. For pages requiring sign-in, share from Safari to update your saved copy.")
            }
            .refreshable { await pdfAccess.refresh(); await model.load() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Add link") { draft.open(account: CaptureInbox.shared.account, scope: ShortcutScope.current) }
                        if pdfAccess.enabled { Button("Import PDF", systemImage: "doc.badge.plus") { importingPDF = true } }
                    } label: { Image(systemName: "plus") }.accessibilityLabel("Add to Saved")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        openVoiceSheet($showingVoice)
                    } label: {
                        Image(systemName: "mic.fill")
                    }.accessibilityLabel("Ask Magpie")
                }
            }
            .navigationDestination(item: $openEpisode) { ArticleView(episode: $0) }
            .quickLookPreview(Binding(get: { pdfActions.file }, set: { if $0 == nil { pdfActions.dismiss() } }))
            .onDisappear { pdfActions.dismiss() }
            .alert("PDF could not be updated", isPresented: Binding(get: { pdfActions.error != nil }, set: { if !$0 { pdfActions.error = nil } })) {
                Button("OK") { pdfActions.error = nil }
            } message: { Text(pdfActions.error ?? "") }
            .confirmationDialog("Delete this PDF and its prepared text?", isPresented: Binding(get: { deletingPDF != nil }, set: { if !$0 { deletingPDF = nil } }), presenting: deletingPDF) { review in
                Button("Delete PDF", role: .destructive) { pdfActions.delete(review) { await model.load() } }
                Button("Cancel", role: .cancel) { pdfActions.cancelDeletion(review) }
            }
            .sheet(isPresented: $importingPDF) { PDFImportView() }
            .onChange(of: auth.sessionOwner) { _, _ in
                replacing = nil
                deletingPDF = nil
                pdfActions.dismiss()
                draft = SavedLinkDraft()
            }
            .sheet(item: $draft.form) { presented in
                NavigationStack {
                    Form {
                        TextField("https://example.com/article", text: Binding(
                            get: { draft.form?.id == presented.id ? draft.address : "" },
                            set: { draft.edit($0, in: presented, scope: ShortcutScope.current) }
                        )).keyboardType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        if let error = draft.error { Text(error).foregroundStyle(.red) }
                        Text(
                            "The link is kept on this device until Magpie can save and prepare it."
                        ).font(.footnote)
                    }
                    .navigationTitle("Add link")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { if draft.form?.id == presented.id { draft.form = nil } }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                guard draft.save(presented, scope: ShortcutScope.current) else { return }
                                UIAccessibility.post(notification: .announcement, argument: "Link saved on this device")
                                Task { await model.load() }
                            }.disabled(draft.address.isEmpty)
                        }
                    }
                }.presentationDetents([.medium])
            }
        }
        .task {
            await pdfAccess.refresh()
            await model.refreshIfNeeded()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if model.episodes.contains(where: \.preparingPDF) { await model.load() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulPositionReported)) { note in
            guard let report = note.object as? PositionReport,
                let index = model.episodes.firstIndex(where: {
                    $0.id == report.episodeID && $0.contentID == report.contentID
                })
            else { return }
            model.episodes[index].positionSeconds = report.seconds
            model.episodes[index].completed = report.completed
            OfflineCache.shared.save(model.episodes, for: .savedArticles)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await pdfAccess.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulSavedChanged)) { _ in
            Task { await pdfAccess.refresh(); await model.load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulEpisodeFiled)) { _ in
            Task { await model.load() }
        }
    }

}

struct SaveArticleButton: View {
    let episode: Episode
    @ObservedObject private var library = SavedLibrary.shared
    @State private var saved = false
    private var isSaved: Bool {
        if let pending = library.queued.first(where: { $0.episode.id == episode.id }) { return pending.save }
        return saved || episode.savedAt != nil || library.episodes.contains { $0.id == episode.id }
    }
    @State private var saving = false
    @State private var error: String?
    var body: some View {
        Button {
            saving = true
            Task {
                do {
                    try await library.save(episode)
                    saved = true
                    let queued = library.queued.contains { $0.episode.id == episode.id }
                    UIAccessibility.post(notification: .announcement,
                        argument: queued ? "Saved on this device. Waiting to sync." : "Saved to Magpie")
                } catch {
                    self.error = (error as? APIError)?.spokenResponse ?? error.localizedDescription
                }
                saving = false
            }
        } label: {
            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
        }
        .disabled(saving)
        .accessibilityLabel(isSaved ? "Saved to Magpie" : "Save for later")
        .alert(
            "Could not save article",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }
}
