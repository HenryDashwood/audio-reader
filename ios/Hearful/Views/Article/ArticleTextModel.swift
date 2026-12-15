import Combine
import Foundation

@MainActor
final class ArticleTextModel: ObservableObject {
    /// An article ready to be shown.
    struct Article: Equatable {
        let body: String
        /// The exact companion used for speech and for locating the native
        /// reading marker among the HTML's visible words.
        let text: String

        init(text: String, html: String?) {
            self.text = text
            body = html.flatMap { $0.isEmpty ? nil : $0 } ?? ArticleDocument.paragraphs(text)
        }
    }


    enum State {
        case loading
        case loaded(Article)
        case failed(String)
    }

    @Published private(set) var state: State = .loading
    /// True when the article on screen came from the cache rather than the
    /// network, so the view can say so — and warn that its pictures, which
    /// are still fetched from the web, will not be there.
    @Published private(set) var isOffline = false
    @Published private(set) var exportContentID: Int?
    @Published private(set) var exportTextVersion: String?
    private let api: HearfulAPIProtocol
    private let cache: OfflineCache

    init(
        api: HearfulAPIProtocol = HearfulAPI(),
        cache: OfflineCache = .shared
    ) {
        self.api = api
        self.cache = cache
    }

    @discardableResult
    func load(episodeID: Int, contentID: Int? = nil) async -> Int? {
        loadGeneration += 1
        let generation = loadGeneration
        let scope = ShortcutScope.current
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        if let cached = cache.article(episodeID: episodeID, contentID: contentID, retainAutomatic: true) {
            exportContentID = cached.contentID
            exportTextVersion = ArticleScript.textVersion(cached.text)
            state = .loaded(Article(text: cached.text, html: cached.html))
        } else {
            exportContentID = nil
            exportTextVersion = nil
            state = .loading
        }
        do {
            let article = try await api.articleText(episodeID: episodeID, contentID: contentID)
            guard generation == loadGeneration, !Task.isCancelled, ShortcutScope.current == scope else { return nil }
            if article.episodeID != episodeID || (contentID != nil && article.contentID != contentID) {
                throw APIError(underlying: "The server returned a different article version")
            }
            guard !article.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw APIError(underlying: "The article has no readable text yet")
            }
            cache.saveArticle(article)
            exportContentID = article.contentID
            exportTextVersion = ArticleScript.textVersion(article.text)
            isOffline = false
            state = .loaded(Article(text: article.text, html: article.html))
            return article.wordCount
        } catch {
            guard generation == loadGeneration, !Task.isCancelled, ShortcutScope.current == scope else { return nil }
            let message = (error as? APIError)?.spokenResponse ?? "Something went wrong."
            // Same rule as everywhere else: an expired session is the one
            // failure the cache must not paper over.
            if (error as? APIError)?.isAuthFailure != true,
                let cached = cache.article(episodeID: episodeID, contentID: contentID)
            {
                isOffline = true
                exportContentID = cached.contentID
                exportTextVersion = ArticleScript.textVersion(cached.text)
                state = .loaded(Article(text: cached.text, html: cached.html))
                return cached.wordCount
            } else {
                isOffline = false
                exportContentID = nil
                exportTextVersion = nil
                state = .failed(message)
                return nil
            }
        }
    }

    private var loadGeneration = 0
    private var isLoading = false
    var needsRetry: Bool {
        guard !isLoading else { return false }
        if case .failed = state { return true }
        return isOffline
    }

    func recoverCached(episodeID: Int, contentID: Int?) {
        if case .loaded = state { return }
        guard let cached = cache.article(episodeID: episodeID, contentID: contentID) else { return }
        exportContentID = cached.contentID
        exportTextVersion = ArticleScript.textVersion(cached.text)
        state = .loaded(Article(text: cached.text, html: cached.html))
        isOffline = true
    }
}
