import Accessibility
import Combine
import Foundation

extension Notification.Name {
    nonisolated static let hearfulSavedChanged = Notification.Name("hearfulSavedChanged")
}

@MainActor
final class SavedLibrary: ObservableObject {
    static let shared = SavedLibrary()
    @Published var episodes: [Episode] = []
    @Published var pending: [CaptureInbox.Capture] = []
    @Published var pendingPDFs: [PDFUploadInbox.Pending] = []
    @Published var error: String?
    @Published var loading = false
    @Published private(set) var replacing = false
    enum DownloadState: Equatable {
        case waiting, downloading, available, failed(String)
        var label: String {
            switch self {
            case .waiting: "Saved · Waiting to download. Magpie will retry automatically."
            case .downloading: "Downloading for offline reading…"
            case .available: "Available offline"
            case .failed(let message): "Download failed: " + message
            }
        }
    }
    struct DownloadKey: Hashable {
        let episodeID: Int
        let contentID: Int?
        init(_ episode: Episode) { episodeID = episode.id; contentID = episode.contentID }
    }
    @Published private(set) var downloads: [DownloadKey: DownloadState] = [:]
    private let api: HearfulAPI
    private let inbox: CaptureInbox
    private let cache: OfflineCache
    private let uploadPDF: (PDFUploadInbox, PDFUploadInbox.Pending) async throws -> Void
    private let announce: (String) -> Void
    @Published private(set) var waitingForNetwork = false
    @Published private(set) var queued: [SavedChanges.Change] = []
    private let offline: () -> Bool
    private let isSignedIn: () -> Bool
    private var removals = Set<Int>()
    private var captureRemovals = Set<UUID>()
    private var preparationWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        api: HearfulAPI = HearfulAPI(), inbox: CaptureInbox = .shared,
        cache: OfflineCache = .shared,
        offline: @escaping () -> Bool = { OfflineRecovery.shared.isOffline },
        isSignedIn: @escaping () -> Bool = { KeychainTokenStore.token != nil },
        announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() },
        uploadPDF: @escaping (PDFUploadInbox, PDFUploadInbox.Pending) async throws -> Void = { try await $0.uploadFromApp($1) }
    ) {
        self.offline = offline
        self.api = api
        self.inbox = inbox
        self.cache = cache
        self.uploadPDF = uploadPDF
        self.announce = announce
        self.isSignedIn = isSignedIn
    }

    private func waitForPreparation() async {
        guard loading || replacing else { return }
        await withCheckedContinuation { preparationWaiters.append($0) }
    }

    private func finishPreparation() {
        let waiters = preparationWaiters
        preparationWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func availability(_ episode: Episode) -> DownloadState {
        downloads[DownloadKey(episode)] ?? .waiting
    }

    private var availabilityIndex = ArticleAvailabilityIndex()
    private var lastRefresh: (account: CaptureInbox.Account, time: ContinuousClock.Instant)?
    private var changeRevision = 0

    func invalidateRefresh() {
        changeRevision += 1
        lastRefresh = nil
    }

    func refreshIfNeeded() async {
        guard let account = currentAccount else { return }
        if let lastRefresh, lastRefresh.account == account, lastRefresh.time.duration(to: .now) < .seconds(30),
           !waitingForNetwork, queued.isEmpty, error == nil, inbox.pending(for: account).isEmpty,
           PDFUploadInbox(directory: inbox.directory).pending(for: account).isEmpty {
            return
        }
        await load()
    }

    private func refreshAvailability() async {
        let generation = self.generation
        let snapshot = episodes
        let available = await availabilityIndex.available(in: cache, episodes: snapshot)
        guard generation == self.generation, !Task.isCancelled else { return }
        var states = downloads
        for episode in snapshot {
            let key = DownloadKey(episode)
            guard states[key] != .downloading else { continue }
            if available.contains(episode.id) {
                states[key] = .available
            } else if states[key] == .available || states[key] == nil { states[key] = .waiting }
        }
        downloads = states
    }

    var needsRetry: Bool {
        waitingForNetwork || !queued.isEmpty || !pending.isEmpty || !pendingPDFs.isEmpty || error != nil || episodes.contains { availability($0) != .available }
    }
    private var generation = 0
    private var schedule = OfflineRetrySchedule()
    func retryIfDue(reset: Bool) async {
        if reset { schedule.reset() }
        if schedule.isDue && needsRetry { await load() }
    }
    private var currentAccount: CaptureInbox.Account? {
        guard let account = inbox.account, account.server == api.baseURL,
            isSignedIn()
        else { return nil }
        return account
    }

    private func queue(_ episode: Episode, save: Bool, account: CaptureInbox.Account) throws {
        let journal = SavedChanges(cache: cache, account: account)
        var changes = try journal.read().filter { $0.episode.id != episode.id }
        var row = episode
        if save {
            row.savedAt = Date()
            if let text = cache.article(episodeID: row.id, contentID: row.contentID) {
                guard cache.saveArticle(text) else { throw CocoaError(.fileWriteUnknown) }
                downloads[DownloadKey(row)] = .available
            }
        }
        changes.append(.init(episode: row, save: save))
        try journal.write(changes)
        queued = changes
        let local = cache.load([Episode].self, for: .savedArticles) ?? episodes
        episodes = SavedChanges.applying(changes, to: local)
        cache.save(episodes, for: .savedArticles)
        invalidateRefresh()
    }

    private func replay(_ journal: SavedChanges, generation: Int) async throws {
        let session = HearfulAPI.RequestSession(server: api.baseURL)
        for change in queued {
            guard currentAccount == journal.account, self.generation == generation, !Task.isCancelled else { return }
            let row = change.episode
            let result: Episode?
            do {
                result = try await session.perform {
                    if change.save {
                        return try await api.saveArticle(episodeID: row.id, savedAt: row.savedAt)
                    }
                    try await api.removeSavedArticle(id: row.id)
                    return nil
                }
            } catch let failure as APIError where [403, 404, 422].contains(failure.statusCode ?? 0) {
                guard currentAccount == journal.account, self.generation == generation, !Task.isCancelled else { return }
                // An inaccessible article must not block unrelated edits forever.
                // The following list refresh restores the server's membership.
                self.error = "Could not sync “\(row.title)”. " + failure.spokenResponse
                result = nil
            }
            guard currentAccount == journal.account, self.generation == generation, !Task.isCancelled else { return }
            // A new local intent may have superseded this one during the request.
            guard queued.contains(where: { $0.id == change.id }) else { continue }
            if let result {
                guard result.id == row.id else { throw APIError(underlying: "Unexpected saved episode") }
                episodes.removeAll { $0.id == row.id }
                episodes.insert(result, at: 0)
            }
            guard cache.save(episodes, for: .savedArticles) else { throw CocoaError(.fileWriteUnknown) }
            let remaining = queued.filter { $0.id != change.id }
            try journal.write(remaining)
            queued = remaining
        }
    }

    func load() async {
        guard !loading, !replacing, removals.isEmpty, captureRemovals.isEmpty,
            let account = currentAccount else { return }
        let generation = self.generation
        loading = true
        defer {
            if self.generation == generation {
                loading = false
                if needsRetry { schedule.failed() } else { schedule.reset() }
                finishPreparation()
            }
        }
        error = nil
        let journal = SavedChanges(cache: cache, account: account)
        do { queued = try journal.read() }
        catch {
            queued = []
            episodes = []
            self.error = "Could not read pending changes to Saved."
            return
        }
        let local = cache.load([Episode].self, for: .savedArticles) ?? episodes
        episodes = OfflineLibraryActions.shared.overlay(SavedChanges.applying(queued, to: local))
        await refreshAvailability()
        guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
        pending = inbox.pending(for: account)
        let pdfInbox = PDFUploadInbox(directory: inbox.directory)
        pendingPDFs = pdfInbox.pending(for: account)
        waitingForNetwork = offline()
        if waitingForNetwork { return }
        do { try await replay(journal, generation: generation) }
        catch {
            guard currentAccount == account, self.generation == generation else { return }
            if (error as? APIError)?.isConnectionFailure == true { waitingForNetwork = true }
            else { self.error = (error as? APIError)?.spokenResponse ?? error.localizedDescription }
            return
        }
        guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
        for pdf in pendingPDFs {
            do { try await uploadPDF(pdfInbox, pdf) }
            catch {
                guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
                self.error = error.localizedDescription
                break
            }
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
        }
        pendingPDFs = pdfInbox.pending(for: account)
        // Library display and preparation are independent of pending uploads.
        // A slow or bad capture must not hide everything already saved.
        do {
            let revision = changeRevision
            let loaded = try await api.savedArticles()
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
            episodes = OfflineLibraryActions.shared.overlay(SavedChanges.applying(queued, to: loaded))
            await refreshAvailability()
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
            if revision == changeRevision { lastRefresh = (account, .now) }
            for episode in loaded { invalidateReplacedPlayback(episode) }
            cache.save(episodes, for: .savedArticles)
        } catch {
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
            if (error as? APIError)?.isAuthFailure == true { episodes = []; return }
            if (error as? APIError)?.isConnectionFailure == true {
                waitingForNetwork = true
                return
            }
            self.error = (error as? APIError)?.spokenResponse ?? "Could not refresh saved articles."
        }
        for capture in pending {
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
            do {
                let episode = try await api.saveArticle(
                    url: capture.url, title: capture.title, html: capture.html,
                    savedAt: capture.createdAt, contentFormat: capture.contentFormat,
                    replaceExisting: capture.replaceExisting == true, createIfMissing: true)
                guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
                invalidateReplacedPlayback(episode)
                episodes.removeAll { $0.id == episode.id }
                episodes.insert(episode, at: 0)
                // Retain the capture if the acknowledged metadata cannot be
                // persisted. A failed text download remains visible/retryable.
                guard cache.save(episodes, for: .savedArticles) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                if episode.documentID == nil {
                    if let message = episode.captureError, !message.isEmpty {
                        throw APIError(spokenResponse: message, underlying: "Article preparation failed")
                    }
                    guard episode.hasText == true || episode.contentID != nil else {
                        throw APIError(spokenResponse: "The link is saved, but its text is not ready. Retry from Saved.", underlying: "Article not prepared")
                    }
                }
                // The server save and local metadata are durable. Downloading
                // text is a separate retryable operation, not another save.
                try inbox.remove(capture)
            } catch {
                guard currentAccount == account, self.generation == generation else { return }
                if (error as? APIError)?.isConnectionFailure == true {
                    waitingForNetwork = true
                    return
                }
                self.error = (error as? APIError)?.spokenResponse ?? error.localizedDescription
                break
            }
        }
        guard currentAccount == account, self.generation == generation else { return }
        pending = inbox.pending(for: account)
        let missing = episodes.filter { ($0.hasText == true || $0.contentID != nil) && availability($0) != .available }
        // At most three downloads in flight, including after reconnection.
        for start in stride(from: 0, to: missing.count, by: 3) {
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for episode in missing[start..<min(start + 3, missing.count)] {
                    group.addTask { await self.download(episode) }
                }
            }
        }
    }

    func download(_ episode: Episode) async {
        guard downloads[DownloadKey(episode)] != .downloading, let account = currentAccount else { return }
        if cache.article(episodeID: episode.id, contentID: episode.contentID, retainAutomatic: true) != nil {
            downloads[DownloadKey(episode)] = .available
            return
        }
        let generation = self.generation
        downloads[DownloadKey(episode)] = .downloading
        do {
            let text = try await withVoiceDeadline(seconds: 10) { [api] in
                try await api.articleText(episodeID: episode.id, contentID: episode.contentID)
            }
            guard currentAccount == account, self.generation == generation, !Task.isCancelled else { return }
            guard text.episodeID == episode.id, episode.contentID == nil || text.contentID == episode.contentID else {
                throw APIError(underlying: "The server returned a different article version")
            }
            guard cache.saveArticle(text) else { throw CocoaError(.fileWriteUnknown) }
            downloads[DownloadKey(episode)] = .available
        } catch {
            guard currentAccount == account, self.generation == generation else { return }
            if error is CancellationError || error is VoiceTimeout
                || (error as? APIError)?.isRetryableDownload == true {
                downloads[DownloadKey(episode)] = .waiting
            } else {
                downloads[DownloadKey(episode)] = .failed((error as? APIError)?.spokenResponse ?? "Could not store the offline copy.")
            }
        }
    }

    func save(_ episode: Episode) async throws {
        guard let account = currentAccount else { throw CaptureInbox.InboxError.signedOut }
        let generation = self.generation
        let journal = SavedChanges(cache: cache, account: account)
        let changes = try journal.read()
        var saved: Episode?
        if !offline() && changes.isEmpty {
            do { saved = try await api.saveArticle(episodeID: episode.id) }
            catch let failure as APIError where failure.isConnectionFailure {
                guard currentAccount == account, self.generation == generation else { throw CaptureInbox.InboxError.signedOut }
                waitingForNetwork = true
            }
        }
        guard currentAccount == account, self.generation == generation else {
            throw CaptureInbox.InboxError.signedOut
        }
        if let saved {
            await download(saved)
        } else {
            try queue(episode, save: true, account: account)
        }
        NotificationCenter.default.post(name: .hearfulSavedChanged, object: nil)
    }

    /// Persist before reporting success, including when the reader is offline.
    func queueLink(_ url: URL) throws {
        guard let account = currentAccount else { throw CaptureInbox.InboxError.signedOut }
        try inbox.save(url: url)
        pending = inbox.pending(for: account)
        NotificationCenter.default.post(name: .hearfulSavedChanged, object: nil)
    }

    func prepareQueuedLinks() async {
        // A library refresh may already be uploading an earlier snapshot of
        // the queue. Wait for it so this new link is prepared too.
        await waitForPreparation()
        await load()
    }

    func remove(_ episode: Episode) async {
        guard let account = currentAccount, removals.insert(episode.id).inserted else { return }
        defer { removals.remove(episode.id) }
        let generation = self.generation
        // Let an already submitted save finish before deleting its bookmark, so
        // a late server response cannot recreate a dismissed article.
        await waitForPreparation()
        guard currentAccount == account, self.generation == generation else { return }
        do {
            let changes = try SavedChanges(cache: cache, account: account).read()
            if offline() || !changes.isEmpty {
                try queue(episode, save: false, account: account)
            } else {
                do { try await api.removeSavedArticle(id: episode.id) }
                catch let failure as APIError where failure.isConnectionFailure {
                    guard currentAccount == account, self.generation == generation else { return }
                    try queue(episode, save: false, account: account)
                }
            }
            guard currentAccount == account, self.generation == generation else { return }
            if let link = episode.link {
                for capture in inbox.pending(for: account) where CaptureInbox.sameArticle(capture.url, link) {
                    try inbox.remove(capture)
                }
            }
            pending = inbox.pending(for: account)
            episodes.removeAll { $0.id == episode.id }
            downloads = downloads.filter { $0.key.episodeID != episode.id }
            error = nil
            cache.save(episodes, for: .savedArticles)
            AccessibilityNotification.Announcement("Removed from Saved: \(episode.title)").post()
        } catch {
            guard currentAccount == account, self.generation == generation else { return }
            self.error = (error as? APIError)?.spokenResponse ?? error.localizedDescription
        }
    }

    func remove(_ capture: CaptureInbox.Capture) async {
        guard currentAccount == capture.account, captureRemovals.insert(capture.id).inserted else { return }
        defer { captureRemovals.remove(capture.id) }
        let generation = self.generation
        await waitForPreparation()
        guard currentAccount == capture.account, self.generation == generation else { return }
        do {
            if inbox.pending(for: capture.account).contains(where: { $0.id == capture.id }) {
                try inbox.remove(capture)
            }
            pending = inbox.pending(for: capture.account)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func file(_ filing: EpisodeFiling, episode: Episode) async {
        if filing == .dismissed {
            // Dismissing this list's bookmark does not claim she read it, or
            // dismiss an independently followed copy from Latest.
            await remove(episode)
        } else if await fileEpisode(filing, episode, api: api) {
            await load()
        }
    }

    func retry(_ episode: Episode) async {
        guard !loading, !replacing, removals.isEmpty, captureRemovals.isEmpty,
            let account = currentAccount else { return }
        let generation = self.generation
        replacing = true
        defer {
            if self.generation == generation {
                replacing = false
                finishPreparation()
            }
        }
        error = nil
        do {
            let updated = try await api.retrySavedArticle(id: episode.id)
            guard currentAccount == account, self.generation == generation else { return }
            if let index = episodes.firstIndex(where: { $0.id == updated.id }) { episodes[index] = updated }
            cache.save(episodes, for: .savedArticles)
            if updated.hasText == true || updated.contentID != nil { await download(updated) }
        } catch {
            guard currentAccount == account, self.generation == generation else { return }
            self.error = (error as? APIError)?.spokenResponse ?? error.localizedDescription
        }
    }

    final class TextReplacement {
        let episode: Episode
        fileprivate let account: CaptureInbox.Account
        fileprivate let generation: Int

        fileprivate init(episode: Episode, account: CaptureInbox.Account, generation: Int) {
            self.episode = episode
            self.account = account
            self.generation = generation
        }
    }

    private weak var latestReplacement: TextReplacement?

    func reviewReplacement(_ episode: Episode) -> TextReplacement? {
        guard let account = currentAccount else { return nil }
        let review = TextReplacement(episode: episode, account: account, generation: generation)
        latestReplacement = review
        return review
    }

    func cancelReplacement(_ review: TextReplacement) {
        if latestReplacement === review { latestReplacement = nil }
    }

    func replace(_ review: TextReplacement) async {
        guard latestReplacement === review, currentAccount == review.account, generation == review.generation else { return }
        latestReplacement = nil
        let episode = review.episode
        guard !loading, !replacing, removals.isEmpty, captureRemovals.isEmpty,
            let account = currentAccount else { return }
        let generation = self.generation
        replacing = true
        defer {
            if self.generation == generation {
                replacing = false
                finishPreparation()
            }
        }
        error = nil
        do {
            let updated = try await api.saveArticle(episodeID: episode.id, replaceExisting: true)
            guard currentAccount == account, self.generation == generation else { return }
            invalidateReplacedPlayback(updated)
            if let index = episodes.firstIndex(where: { $0.id == updated.id }) { episodes[index] = updated }
            cache.save(episodes, for: .savedArticles)
            await download(updated)
            guard currentAccount == account, self.generation == generation else { return }
            let message = "Saved text replaced: \(updated.title)"
            switch availability(updated) {
            case .available: announce(message)
            case .waiting: announce("\(message). Waiting to download for offline reading.")
            case .downloading: announce("\(message). Downloading for offline reading.")
            case .failed(let reason): announce("\(message). Offline download failed. \(reason)")
            }
            NotificationCenter.default.post(name: .hearfulSavedChanged, object: updated)
        } catch {
            guard currentAccount == account, self.generation == generation else { return }
            self.error = (error as? APIError)?.spokenResponse ?? error.localizedDescription
        }
    }

    private func invalidateReplacedPlayback(_ updated: Episode) {
        let player = PlaybackCoordinator.shared
        if let current = player.currentEpisode, current.id == updated.id,
            current.contentID != updated.contentID
        {
            player.clear()
        }
    }

    func clear() {
        generation += 1
        lastRefresh = nil
        availabilityIndex = ArticleAvailabilityIndex()
        schedule.reset()
        loading = false
        replacing = false
        finishPreparation()
        episodes = []
        downloads = [:]
        pending = []
        pendingPDFs = []
        queued = []
        waitingForNetwork = false
        error = nil
    }
}
