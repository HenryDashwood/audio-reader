import SwiftUI

/// One show's episodes, newest first.
struct ShowDetailView: View {
    let show: Show
    @StateObject private var model = EpisodeListModel()
    @ObservedObject private var player = PlaybackCoordinator.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The episode whose page is open, if any.
    @State private var openEpisode: Episode?
    @State private var searchText = ""
    @State private var managingSources = false
    @State private var refreshedShow: Show?
    @State private var downloadPrompt: DownloadPrompt?
    @FocusState private var searchFocused: Bool

    var body: some View {
        List {
            PendingLibraryChanges()
            Section {
                showHeader
                if let description = show.description, !description.isEmpty {
                    Text(description).font(.callout).foregroundStyle(.secondary)
                }
                subscriptionNotices
            }

            Section {
                // Kept inside the section rather than in its header: a plain
                // list pins section headers beneath the navigation bar, where
                // this label would take space long after it had done its job.
                Text(model.isSearching ? "Results" : show.itemsSectionTitle)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .listRowInsets(
                        EdgeInsets(top: 12, leading: 20, bottom: 8, trailing: 20))
                    .listRowSeparator(.hidden)
                if model.isOffline {
                    Label(model.isSearching ? "On this device — the full archive needs a connection" : "Offline — showing saved \(show.itemNoun)s", systemImage: "wifi.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                switch model.state {
                case .loading:
                    HStack { Spacer(); ProgressView(); Spacer() }
                case .failed(let message):
                    Text(message).foregroundStyle(.secondary)
                // Said rather than shown as an empty list: a search that found
                // nothing and a show still loading look identical otherwise,
                // and under VoiceOver both are simply silence.
                case .loaded(let episodes) where episodes.isEmpty && model.isSearching:
                    Text("Nothing in \(show.title) matches “\(searchText)”.")
                        .foregroundStyle(.secondary)
                case .loaded(let episodes):
                    ForEach(episodes) { episode in
                        EpisodeRow(
                            episode: episode,
                            progress: player.listeningProgress(for: episode),
                            player: player
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { openEpisode = episode }
                        // A podcast or publication page keeps every item and
                        // only changes whether it has been played or read.
                        // Dismissal is deliberately confined to Latest.
                        .episodeFilingActions(for: episode, allowsDismissal: false) { filing in
                            Task { await model.file(filing, episode: episode) }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        // No title in the bar: the show's name is the first thing on the page
        // already, in the header a few points below it.
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $managingSources, onDismiss: {
            Task {
                refreshedShow = try? await HearfulAPI().shows().first { $0.id == show.id }
                await model.load(showID: show.id, query: searchText)
            }
        }) {
            FeedSourcesView(show: refreshedShow ?? show)
        }
        .navigationDestination(item: $openEpisode) { episode in
            ArticleView(episode: episode) { wordCount in
                model.learnedWordCount(wordCount, for: episode.id, showID: show.id)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                MicToolbarButton()
            }
            ToolbarItem(placement: .topBarTrailing) {
                SearchToolbarButton(label: "Search this show", focused: $searchFocused)
            }
        }
        // Hidden until a pull-down, like the library's. Two reasons: the
        // episodes arrive after the page does, and a field pinned under the
        // title restyles itself the moment the list grows long enough to
        // scroll — a flicker on every visit; and the page is less cluttered
        // without it. The toolbar button above is what keeps it findable.
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Search this show")
        .searchFocused($searchFocused)
        .onReceive(NotificationCenter.default.publisher(for: .hearfulRetryOffline)) { _ in
            if model.isOffline { model.searchNow(searchText, showID: show.id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulSubscriptionsChanged)) { _ in
            model.searchNow(searchText, showID: show.id)
        }
        .onChange(of: searchText) { _, text in
            model.queryChanged(text, showID: show.id)
        }
        .onSubmit(of: .search) { model.searchNow(searchText, showID: show.id) }
        .task { await model.load(showID: show.id, query: searchText) }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulEpisodeFiled)) { note in
            if let change = note.object as? EpisodeFiling.Change {
                model.filed(change)
            }
        }
        // Listening moves the rows too; see the same hook in Latest.
        .onReceive(NotificationCenter.default.publisher(for: .hearfulPositionReported)) { note in
            if let report = note.object as? PositionReport {
                model.progressed(report, showID: show.id)
            }
        }
    }

    private var showHeader: some View {
        // Give the title the full row at accessibility sizes, keeping the
        // menu beside it without squeezing the text against the artwork.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout {
            Artwork(url: show.artworkURL, title: show.title, size: 88)
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(show.title).font(.title3.weight(.semibold))
                    Text((refreshedShow ?? show).itemCountLabel)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                managementMenu
            }
        }
    }

    private var managementMenu: some View {
        Menu {
            Button {
                managingSources = true
            } label: {
                Label("Manage sources", systemImage: "link")
            }
            if !unplayedToDownload.isEmpty {
                Button {
                    downloadPrompt = EpisodeDownloads.shared.requestFromTap(unplayedToDownload)
                } label: {
                    Label(
                        unplayedToDownload.count == 1
                            ? "Download unplayed episode" : "Download \(unplayedToDownload.count) unplayed episodes",
                        systemImage: "arrow.down.circle")
                }
            }
            Divider()
            // The catalog keeps the feed and its positions, so unsubscribing
            // stays one tap and reversible, just like the voice path.
            Button(role: .destructive) {
                Task {
                    if await model.unsubscribe(showID: show.id, title: show.title, forwarded: show.forwarded == true) {
                        dismiss()
                    }
                }
            } label: {
                Label("Unsubscribe", systemImage: "minus.circle")
            }
            .accessibilityLabel("Unsubscribe from \(show.title)")
        } label: {
            Group {
                if model.unsubscribing {
                    ProgressView()
                } else {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .semibold))
                }
            }
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .background(.quaternary, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .menuOrder(.fixed)
        .disabled(model.unsubscribing)
        .accessibilityLabel(model.unsubscribing ? "Unsubscribing from \(show.title)" : "Manage \(show.title)")
        .accessibilityHint("Manage sources, download episodes or unsubscribe")
        .downloadPrompt($downloadPrompt)
    }

    /// The newest unplayed episodes not already on the phone. Capped, so a
    /// show with years of back catalogue cannot fill the phone in one tap.
    private var unplayedToDownload: [Episode] {
        guard case .loaded(let episodes) = model.state, !model.isSearching else { return [] }
        let downloads = EpisodeDownloads.shared
        return Array(episodes.filter { episode in
            guard episode.audioURL != nil,
                player.listeningProgress(for: episode) != .played,
                episode.dismissed != true
            else { return false }
            if case .failed = downloads.record(for: episode.id)?.status { return true }
            return downloads.record(for: episode.id) == nil
        }.prefix(5))
    }

    @ViewBuilder
    private var subscriptionNotices: some View {
        if show.forwarded == true {
            // Magpie cannot reach the rule in her other inbox; without this
            // she would expect the emails to stop.
            Text("This newsletter is forwarded from your own email. Unsubscribing here hides it in Magpie; to stop the emails, remove the forwarding rule there.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if let message = model.unsubscribeError {
            Text(message).font(.callout).foregroundStyle(.red)
        }
    }
}

struct EpisodeRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let episode: Episode
    /// How far through it she is, where the caller knows better than the
    /// episode payload does — the player's live clock for the episode it has
    /// loaded. Nil means the payload's own saved position.
    var progress: ListeningProgress? = nil
    @ObservedObject var player: PlaybackCoordinator
    var isSavedList = false
    var canPlay = true

    private var isCurrent: Bool { player.currentEpisode?.id == episode.id }
    private var playing: Bool { isCurrent && player.isPlaying }

    var body: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            summary
            if canPlay {
                Button {
                    if isCurrent { player.toggle() } else { player.playReportingFailure(episode) }
                } label: {
                    Image(systemName: playing ? "pause.circle.fill" : "play.circle")
                        .font(.title3)
                        .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                // .plain so the button claims only its own glyph; a bordered
                // button inside a List row swallows the whole row's taps.
                .buttonStyle(.plain)
                .accessibilityLabel(playLabel)
                .accessibilityHint(hint)
            }
        }
        .padding(.vertical, 2)
    }

    private var playLabel: String {
        if playing { return "Pause \(episode.title)" }
        return isCurrent ? "Resume \(episode.title)" : "Play \(episode.title)"
    }

    private var summary: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            if !isSavedList || episode.imageURL != nil {
                Artwork(url: episode.imageURL, title: episode.feedTitle ?? "", size: isSavedList ? 36 : 56, neutralFallback: isSavedList)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if let feedTitle = episode.feedTitle, !feedTitle.isEmpty {
                    Text(feedTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                EpisodeMetadata(episode: episode, progress: resolvedProgress)
                if let description = episode.description, !description.isEmpty {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Double tap to open this \(episode.isArticle ? "post" : "episode")")
    }

    private var resolvedProgress: ListeningProgress {
        progress ?? episode.listeningProgress
    }

    /// The hint changes with the state, because the action does: playing a
    /// half-finished episode picks it up where she left off.
    private var hint: String {
        if playing { return "Double tap to pause" }
        if isCurrent { return "Double tap to resume" }
        return switch resolvedProgress {
        case .inProgress: "Double tap to carry on where you left off"
        case .played: "Double tap to play again from the start"
        case .unplayed: "Double tap to play"
        }
    }
}

/// Keeps short metadata labels intact while adapting from compact rows to the
/// largest Dynamic Type sizes. A compressible HStack lets Text hyphenate words
/// in a length; these candidates wrap between fields instead.
private struct EpisodeMetadata: View {
    let episode: Episode
    let progress: ListeningProgress
    @ObservedObject private var downloads = EpisodeDownloads.shared

    private var length: String? {
        episode.isArticle
            ? formatWordCount(episode.wordCount)
            : formatLength(seconds: episode.durationSeconds)
    }
    private var progressLabel: String? { progress.label }
    /// "Downloaded", "Downloading 40%" and so on; nil when not downloaded.
    private var downloadLabel: String? { downloads.record(for: episode.id)?.statusLabel }
    private var hasPrimary: Bool { episode.publishedAt != nil || length != nil }
    private var hasStatus: Bool { progressLabel != nil || episode.dismissed == true || downloadLabel != nil }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                if hasPrimary { primary }
                if hasPrimary && hasStatus { Text("·") }
                if hasStatus { status }
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 2) {
                if hasPrimary {
                    primary.fixedSize(horizontal: true, vertical: false)
                }
                if hasStatus {
                    status.fixedSize(horizontal: true, vertical: false)
                }
            }

            fields
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var primary: some View {
        HStack(spacing: 6) {
            if let published = episode.publishedAt {
                Text(published, format: .dateTime.day().month(.abbreviated))
            }
            if let length {
                if episode.publishedAt != nil { Text("·") }
                Text(length)
            }
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            if let progressLabel {
                // Positions have been recorded all along; this is the first
                // visible evidence that she has heard or started an item.
                Text(progressLabel)
                    .foregroundStyle(
                        progress == .played
                            ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            }
            if episode.dismissed == true {
                if progressLabel != nil { Text("·") }
                // Said rather than implied: a filed item otherwise looks like
                // every other row when viewed inside its show.
                Text("Not in Latest")
            }
            if let downloadLabel {
                if progressLabel != nil || episode.dismissed == true { Text("·") }
                Text(downloadLabel)
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let published = episode.publishedAt {
                Text(published, format: .dateTime.day().month(.abbreviated))
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let length {
                Text(length).fixedSize(horizontal: true, vertical: false)
            }
            if let progressLabel {
                Text(progressLabel)
                    .foregroundStyle(
                        progress == .played
                            ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    .fixedSize(horizontal: true, vertical: false)
            }
            if episode.dismissed == true {
                Text("Not in Latest").fixedSize(horizontal: true, vertical: false)
            }
            if let downloadLabel {
                Text(downloadLabel).fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

@MainActor
final class EpisodeListModel: ObservableObject {
    enum State {
        case loading
        case loaded([Episode])
        case failed(String)
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var unsubscribing = false
    @Published private(set) var unsubscribeError: String?
    /// True when the episodes on screen came from the cache rather than the
    /// network, so the view can say so.
    @Published private(set) var isOffline = false
    /// True when the list on screen answers a search rather than being the
    /// show. The difference matters to what an empty list means.
    @Published private(set) var isSearching = false
    private let api: HearfulAPIProtocol
    private let cache: OfflineCache
    private let debounce: Duration
    private var requestRevision = 0
    private var latestFullRequest = 0
    /// The search in flight, including the pause before it starts. Not private
    /// so tests can await it: sleeping for longer than the debounce instead
    /// passes on a quiet machine and fails on a loaded one, which is the worst
    /// kind of test — it fails for people who did not touch this code.
    private(set) var pending: Task<Void, Never>?

    /// The debounce collapses a burst of keystrokes into one request, the same
    /// reason as the directory search: each one is a database scan across a
    /// whole archive, and a fast typist would start a dozen of them.
    init(
        api: HearfulAPIProtocol = HearfulAPI(),
        cache: OfflineCache = .shared,
        debounce: Duration = .milliseconds(300)
    ) {
        self.api = api
        self.cache = cache
        self.debounce = debounce
    }

    func load(showID: Int, query: String = "") async {
        pending?.cancel()
        requestRevision += 1
        await fetch(showID: showID, query: query, request: requestRevision)
    }

    /// Called on every keystroke: search after a pause in typing.
    func queryChanged(_ query: String, showID: Int) {
        schedule(query, showID: showID, after: debounce)
    }

    /// Called from the keyboard's Search key: no waiting.
    func searchNow(_ query: String, showID: Int) {
        schedule(query, showID: showID, after: .zero)
    }

    private func schedule(_ query: String, showID: Int, after delay: Duration) {
        pending?.cancel()
        requestRevision += 1
        let request = requestRevision
        // Existing rows stay on screen until fresher ones replace them, so the
        // list updates in place rather than flickering through a spinner.
        pending = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            await self?.fetch(showID: showID, query: query, request: request)
        }
    }

    private func fetch(showID: Int, query text: String, request: Int) async {
        guard request == requestRevision, !Task.isCancelled else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = trimmed.isEmpty ? nil : trimmed
        if query == nil { latestFullRequest = request }
        let scope = ShortcutScope.current
        let local = cache.load([Episode].self, for: .episodes(showID: showID)).map { episodes in
            episodes.filter { episode in
                guard let query else { return true }
                return (episode.title + " " + (episode.description ?? "")).localizedCaseInsensitiveContains(query)
            }
        }
        if let local {
            state = .loaded(local)
            isSearching = query != nil
            isOffline = query != nil
        }
        do {
            let fetched = try await api.episodes(showID: showID, query: query)
            let episodes = OfflineLibraryActions.shared.overlay(fetched).map { episode in
                scope.map { PodcastProgressJournal.shared.overlay(episode, owner: $0) } ?? episode
            }
            guard !Task.isCancelled, ShortcutScope.current == scope else { return }
            // Only the whole show is worth keeping. Writing a result set here
            // would leave the cache holding three episodes about volcanoes and
            // call them the show — and the next time she opened it with no
            // signal, that is what she would get.
            if query == nil, request == latestFullRequest {
                cache.save(episodes, for: .episodes(showID: showID))
            }
            guard request == requestRevision else { return }
            isSearching = query != nil
            isOffline = false
            state = .loaded(episodes)
        } catch {
            guard request == requestRevision, !Task.isCancelled, ShortcutScope.current == scope else { return }
            let message = (error as? APIError)?.spokenResponse ?? "Something went wrong."
            isSearching = query != nil
            if (error as? APIError)?.isAuthFailure != true, let cached = local {
                isOffline = true
                state = .loaded(cached)
            } else {
                isOffline = false
                state = .failed(message)
            }
        }
    }

    /// Marks an item played/read, or marks it unplayed/unread again.
    ///
    /// The row stays — this is her whole library, not the "what's new" list —
    /// and changes its label instead, so the action she just took is visible
    /// on the thing she took it on.
    func file(_ filing: EpisodeFiling, episode: Episode) async {
        guard await fileEpisode(filing, episode, api: api) else { return }
        filed(.init(episodeID: episode.id, filing: filing))
    }

    /// The same having happened elsewhere — by voice, or from the Latest list.
    func filed(_ change: EpisodeFiling.Change) {
        guard case .loaded(let episodes) = state else { return }
        state = .loaded(
            episodes.map { episode in
                guard episode.id == change.episodeID else { return episode }
                var updated = episode
                switch change.filing {
                case .played:
                    updated.completed = true
                case .dismissed:
                    updated.dismissed = true
                case .restored:
                    updated.completed = false
                    updated.dismissed = false
                    // The backend rewinds it, and the row would otherwise go
                    // on offering to carry on from where it stopped.
                    updated.positionSeconds = 0
                }
                return updated
            })
    }

    /// Where she has got to, as just reported to the backend: the row keeps
    /// step with the player, and the saved copy of this show with the row.
    /// A search result is not the show's saved list, so that is updated on
    /// its own, as learnedWordCount does.
    func progressed(_ report: PositionReport, showID: Int) {
        guard case .loaded(let episodes) = state else { return }
        let updated = episodesByApplyingPositionReport(episodes, report)
        state = .loaded(updated)

        if isSearching {
            guard let cached = cache.load([Episode].self, for: .episodes(showID: showID))
            else { return }
            cache.save(
                episodesByApplyingPositionReport(cached, report),
                for: .episodes(showID: showID))
        } else {
            cache.save(updated, for: .episodes(showID: showID))
        }
    }

    /// The full text is fetched only after the row opens, so fold its newly
    /// known length into the row and the saved copy of this show.
    func learnedWordCount(_ wordCount: Int, for episodeID: Int, showID: Int) {
        guard case .loaded(let episodes) = state else { return }
        let updated = episodesByUpdatingWordCount(
            episodes, episodeID: episodeID, wordCount: wordCount)
        state = .loaded(updated)

        if isSearching {
            guard let cached = cache.load(
                [Episode].self, for: .episodes(showID: showID))
            else { return }
            cache.save(
                episodesByUpdatingWordCount(
                    cached, episodeID: episodeID, wordCount: wordCount),
                for: .episodes(showID: showID))
        } else {
            cache.save(updated, for: .episodes(showID: showID))
        }
    }

    /// True on success, so the view can pop back to the library.
    func unsubscribe(showID: Int, title: String, forwarded: Bool = false) async -> Bool {
        guard !unsubscribing else { return false }
        unsubscribing = true
        unsubscribeError = nil
        defer { unsubscribing = false }
        do {
            try await api.unsubscribe(showID: showID)
            NotificationCenter.default.post(name: .hearfulSubscriptionsChanged, object: nil)
            var announcement = "Unsubscribed from \(title)."
            if forwarded {
                announcement += " To stop the emails, remove the forwarding rule in your own email."
            }
            AccessibilityNotification.Announcement(announcement).post()
            return true
        } catch let error as APIError {
            unsubscribeError = error.spokenResponse
        } catch {
            unsubscribeError = "Something went wrong."
        }
        return false
    }
}
