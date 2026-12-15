import Foundation
import OSLog

// nonisolated: the cache is called from the main actor and from background
// tasks alike, and Logger is documented thread-safe.
private nonisolated let log = Logger(subsystem: "com.henrydashwood.hearful", category: "cache")

/// The last successful answer to each list request, kept on disk.
///
/// Every screen in this app is a live request, so a weak signal used to turn
/// the whole library into "Could not load what you follow" — an apology, with no
/// way forward, for someone who cannot check whether the Wi-Fi is the problem.
/// Holding the previous answer means the shows are still there, still
/// playable if they are downloaded, and the failure is a note rather than a
/// wall.
///
/// Not a substitute for downloads: episode audio still needs the network.
/// What this fixes is the app forgetting everything it already knew.
nonisolated struct OfflineCache {
    static let shared = OfflineCache()

    enum Key: Equatable {
        case savedArticles
        case articleVersion(episodeID: Int, contentID: Int)
        case shows
        case recentEpisodes
        case episodes(showID: Int)
        /// One article's text. Unlike episode audio, an article is small
        /// enough that having read it once is enough to keep it.
        case articleText(episodeID: Int)

        var filename: String {
            switch self {
            case .savedArticles: "saved-articles.json"
            case .articleVersion(let episodeID, let contentID): "article-\(episodeID)-version-\(contentID).json"
            case .shows: "shows.json"
            case .recentEpisodes: "recent-episodes.json"
            case .episodes(let showID): "show-\(showID)-episodes.json"
            case .articleText(let episodeID): "article-\(episodeID).json"
            }
        }
    }

    let directory: URL

    /// Application Support rather than Caches: the system may empty Caches
    /// under disk pressure, and the one moment this has to work is the moment
    /// there is no network to refill it from.
    init(directory: URL? = nil) {
        self.directory =
            directory
            ?? URL.applicationSupportDirectory.appending(path: "OfflineCache", directoryHint: .isDirectory)
    }

    @discardableResult
    func save(_ value: some Encodable, for key: Key) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try Self.encoder.encode(value).write(to: file(for: key), options: .atomic)
            return true
        } catch {
            // A cache that cannot be written is not a reason to fail the
            // request that just succeeded.
            log.notice("could not cache \(key.filename): \(error.localizedDescription)")
            return false
        }
    }

    /// Discarding unopened downloads must never delete the main cache.
    var automaticArticles: OfflineCache {
        OfflineCache(directory: directory.appending(path: "RecentArticles", directoryHint: .isDirectory))
    }

    /// Exact versions may also exist in the legacy unversioned slot. An
    /// unknown selection uses only the last resolved copy, never a guessed
    /// version from a directory listing.
    func article(episodeID: Int, contentID: Int? = nil, retainAutomatic: Bool = false) -> EpisodeText? {
        let selectedID = contentID ?? load([Episode].self, for: .savedArticles)?.first { $0.id == episodeID }?.contentID
        let key: Key = selectedID.map { .articleVersion(episodeID: episodeID, contentID: $0) }
            ?? .articleText(episodeID: episodeID)
        func valid(_ value: EpisodeText) -> Bool {
            value.episodeID == episodeID && (selectedID == nil || value.contentID == selectedID)
                && !value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let value = load(EpisodeText.self, for: key), valid(value) { return value }
        if key != .articleText(episodeID: episodeID),
           let legacy = load(EpisodeText.self, for: .articleText(episodeID: episodeID)), valid(legacy) { return legacy }
        if selectedID == nil, let automatic = automaticArticles.load(EpisodeText.self, for: key),
           automatic.contentID == nil, valid(automatic) {
            if retainAutomatic { save(automatic, for: key) }
            return automatic
        }
        return nil
    }

    func cachedEpisode(id: Int) -> Episode? {
        let lists: [Key] = [.savedArticles, .recentEpisodes]
            + (load([Show].self, for: .shows) ?? []).map { .episodes(showID: $0.id) }
        return lists.lazy.compactMap { load([Episode].self, for: $0)?.first { $0.id == id } }.first
    }

    /// Keep the canonical version and last resolved selection together for
    /// readers opened from older list metadata. Progress-only acknowledgements
    /// must not change the currently selected article.
    @discardableResult
    func saveArticle(_ article: EpisodeText, select: Bool = true) -> Bool {
        guard article.episodeID > 0, article.contentID == nil || article.contentID! > 0,
              !article.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let version = article.contentID {
            guard save(article, for: .articleVersion(episodeID: article.episodeID, contentID: version)) else { return false }
        }
        if select || article.contentID == nil {
            guard save(article, for: .articleText(episodeID: article.episodeID)) else { return false }
        } else if load(EpisodeText.self, for: .articleText(episodeID: article.episodeID))?.contentID == article.contentID {
            _ = save(article, for: .articleText(episodeID: article.episodeID))
        }
        NotificationCenter.default.post(name: .hearfulArticleCached, object: article.episodeID)
        return true
    }

    func load<T: Decodable>(_ type: T.Type, for key: Key) -> T? {
        guard let data = try? Data(contentsOf: file(for: key)) else { return nil }
        do {
            return try Self.decoder.decode(type, from: data)
        } catch {
            // Written by an older version whose shape has since changed.
            log.notice("discarding unreadable cache \(key.filename)")
            try? FileManager.default.removeItem(at: file(for: key))
            return nil
        }
    }

    /// Everything, for signing out: the next person to sign in on this phone
    /// must not be shown the last person's library.
    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    fileprivate func file(for key: Key) -> URL {
        directory.appending(path: key.filename)
    }

    // Both ends are ours, so a plain ISO 8601 date round-trips — unlike the
    // API decoder, which has to tolerate whatever the feed provided.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    fileprivate static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}


/// A cache file is replaced atomically. Validate a new file once, then use
/// its identity for later availability checks without reading the article.
actor ArticleAvailabilityIndex {
    private struct Stamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
        let episodeID: Int
        let contentID: Int?
    }
    private var valid: [URL: Stamp] = [:]

    func available(in cache: OfflineCache, episodes: [Episode]) -> Set<Int> {
        var next: [URL: Stamp] = [:]
        var ids = Set<Int>()
        for episode in episodes {
            var keys: [OfflineCache.Key] = [.articleText(episodeID: episode.id)]
            if let version = episode.contentID {
                keys.insert(.articleVersion(episodeID: episode.id, contentID: version), at: 0)
            }
            for key in keys {
                let url = cache.file(for: key)
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let inode = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber,
                      let modified = attributes[.modificationDate] as? Date else { continue }
                let stamp = Stamp(inode: inode.uint64Value, size: size.uint64Value, modified: modified,
                                  episodeID: episode.id, contentID: episode.contentID)
                if valid[url] != stamp {
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                          let value = try? OfflineCache.decoder.decode(EpisodeText.self, from: data),
                          value.episodeID == episode.id,
                          episode.contentID == nil || value.contentID == episode.contentID,
                          !value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                }
                next[url] = stamp
                ids.insert(episode.id)
                break
            }
        }
        valid = next
        return ids
    }
}
