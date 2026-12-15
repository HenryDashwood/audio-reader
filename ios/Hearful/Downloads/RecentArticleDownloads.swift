import Foundation

/// A rolling set of speculative downloads. Eviction never touches a saved or opened copy.
@MainActor
final class RecentArticleDownloads {
    static let shared = RecentArticleDownloads()
    static let enabledKey = "Hearful.downloads.recentArticles"
    private var task: Task<Void, Never>?

    func refresh() {
        task?.cancel()
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.enabledKey) as? Bool ?? true else {
            OfflineCache.shared.automaticArticles.clear()
            return
        }
        let session = HearfulAPI.RequestSession()
        guard let scope = session.scope, OfflineRecovery.shared.canDownloadArticles,
              let rows = OfflineCache.shared.load([Episode].self, for: .recentEpisodes) else { return }
        task = Task {
            await Self.prepare(rows, cache: .shared, api: HearfulAPI()) {
                ShortcutScope.current == scope && OfflineRecovery.shared.canDownloadArticles
            }
        }
    }

    static func prepare(_ rows: [Episode], cache: OfflineCache, api: HearfulAPI, allowed: () -> Bool) async {
        guard allowed(), !Task.isCancelled else { return }
        let session = HearfulAPI.RequestSession(server: api.baseURL)
        let recent = rows.lazy.filter {
            $0.audioURL == nil && $0.hasText == true && $0.completed != true && $0.dismissed != true
                && $0.savedAt == nil && $0.contentID == nil && $0.documentID == nil
        }.prefix(5)
        let automatic = cache.automaticArticles
        let keep = Set(recent.map { OfflineCache.Key.articleText(episodeID: $0.id).filename })
        let files = try? FileManager.default.contentsOfDirectory(at: automatic.directory, includingPropertiesForKeys: nil)
        for file in files ?? [] where !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
        for episode in recent {
            guard allowed(), !Task.isCancelled else { return }
            guard cache.article(episodeID: episode.id) == nil else { continue }
            do {
                let text = try await session.perform { try await api.automaticArticleText(episodeID: episode.id) }
                guard allowed(), !Task.isCancelled else { return }
                guard text.episodeID == episode.id, text.contentID == nil, (text.wordCount ?? 0) > 0,
                      cache.article(episodeID: episode.id) == nil else { continue }
                automatic.saveArticle(text)
            } catch let failure as APIError where failure.statusCode == 422 || failure.statusCode == 404 {
                continue
            } catch {
                // A later refresh can retry. Never compete with a rate limit or alert for speculative work.
                return
            }
        }
    }
}

extension HearfulAPI {
    func automaticArticleText(episodeID: Int) async throws -> EpisodeText {
        var request = request("GET", "episodes/\(episodeID)/text")
        request.allowsCellularAccess = false
        request.allowsExpensiveNetworkAccess = false
        request.allowsConstrainedNetworkAccess = false
        return try await send(request)
    }
}
