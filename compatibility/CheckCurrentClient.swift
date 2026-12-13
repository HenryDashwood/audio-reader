import Foundation

struct Exchange: Decodable, Sendable {
    let name: String
    let method: String
    let path: String
    let status: Int
    let response: String
}

struct ContractFailure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw ContractFailure(description: message) }
}

// Immutable per-request transport; no shared mutable state across async calls.
final class ReplayTransport: DataTransport, Sendable {
    let exchange: Exchange
    let expectedBody: Data?

    init(_ exchange: Exchange, expectedBody: Data?) {
        self.exchange = exchange
        self.expectedBody = expectedBody
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        let path = url.path + (url.query.map { "?" + $0 } ?? "")
        try require(request.httpMethod == exchange.method, "HTTP method changed: \(exchange.name)")
        try require(path == exchange.path, "Path changed: \(path), expected \(exchange.path)")
        if let expectedBody {
            let expected = try JSONSerialization.jsonObject(with: expectedBody) as! NSDictionary
            var actual = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
            // Device locale/timezone vary across machines; backend fixtures are locale independent.
            actual.removeValue(forKey: "country")
            actual.removeValue(forKey: "timezone")
            // Swift omits nil optional fields while Python JSON fixtures may include explicit nulls.
            let expectedWithoutNulls = (expected as! [String: Any]).filter { !($0.value is NSNull) }
            try require(
                NSDictionary(dictionary: actual).isEqual(to: expectedWithoutNulls),
                "Request JSON changed for \(exchange.name): actual=\(actual) expected=\(expectedWithoutNulls)"
            )
        } else {
            try require(request.httpBody == nil, "Unexpected request body: \(exchange.name)")
        }
        return (
            Data(exchange.response.utf8),
            HTTPURLResponse(url: url, statusCode: exchange.status, httpVersion: nil, headerFields: nil)!
        )
    }
}

@main
struct CheckCurrentClient {
    static func main() async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let exchanges = try JSONDecoder().decode([Exchange].self, from: data)
        let raw = try JSONSerialization.jsonObject(with: data) as! [[String: Any]]

        var podcastRevision: String?
        var articleRevision: String?
        var articleTextVersion: String?
        var articleContentID: Int?

        for (index, exchange) in exchanges.enumerated() {
            let body = raw[index]["request"]
            let expectedBody = body is NSNull ? nil : try body.map { try JSONSerialization.data(withJSONObject: $0) }
            let api = HearfulAPI(
                baseURL: AppConfiguration.apiBaseURL,
                transport: ReplayTransport(exchange, expectedBody: expectedBody)
            )
            switch exchange.name {
            case "me":
                let info = try await api.me()
                try require(info.aiDataSharingConsented, "Consent lost")
            case "feeds":
                let shows = try await api.shows()
                try require(shows.first?.id == 101, "Subscription lost")
            case "episodes":
                let episodes = try await api.episodes(showID: 101)
                try require(episodes.count == 2, "Feed episodes lost")
            case "episodesQuery":
                // Android sends limit=50&q=; Swift exercises /feeds/101/episodes above.
                continue
            case "recent":
                let recent = try await api.recentEpisodes(limit: 30)
                try require(recent.count == 2, "Latest episodes lost")
            case "saved":
                _ = try await api.savedArticles()
            case "episode":
                let episode = try await api.episode(id: 201)
                try require(episode.audioURL?.absoluteString == "https://cdn.example.com/201.mp3", "Audio URL lost")
                try require(episode.publishedAt != nil, "Current Swift client cannot decode date")
                try require(episode.progressRevision?.count == 64, "Podcast progress_revision lost")
                podcastRevision = episode.progressRevision
            case "podcastProgress":
                let expectedRev = try podcastRevision ?? { throw ContractFailure(description: "Missing podcast revision") }()
                let report = PodcastProgressReport(
                    requestID: "contract-podcast-progress-1",
                    expectedRevision: expectedRev,
                    seconds: 45.5,
                    completed: false
                )
                let receipt = try await api.reportPodcastProgress(episodeID: 201, report: report)
                try require(receipt.episode.positionSeconds == 45.5, "Guarded podcast position lost")
                try require(!receipt.changedSinceAcceptance, "Guarded podcast revision mismatch")
            case "text":
                let text = try await api.articleText(episodeID: 202)
                try require(text.text.hasPrefix("An article available offline."), "Article text lost")
                guard let progress = text.articleProgress, progress.isValid else {
                    throw ContractFailure(description: "Valid article_progress missing on GET /text")
                }
                articleRevision = progress.revision
                articleTextVersion = progress.textVersion
                articleContentID = progress.contentID
            case "articlePlayback":
                guard let playback = try await api.articlePlayback(id: 202) else {
                    throw ContractFailure(description: "Article playback snapshot lost")
                }
                try require(playback.episode.id == 202, "Article playback episode ID lost")
                try require(playback.progress.isValid, "Article playback progress invalid")
            case "articleProgress":
                let expectedRev = try articleRevision ?? { throw ContractFailure(description: "Missing article revision") }()
                let version = try articleTextVersion ?? { throw ContractFailure(description: "Missing text version") }()
                let report = ArticleProgressReport(
                    requestID: "contract-article-progress-1",
                    expectedRevision: expectedRev,
                    textVersion: version,
                    contentID: articleContentID,
                    offsetUTF16: 30,
                    completed: false
                )
                let receipt = try await api.reportArticleProgress(episodeID: 202, report: report)
                try require(receipt.progress.bookmark?.offsetUTF16 == 30, "Article bookmark offset lost")
                try require(!receipt.changedSinceAcceptance, "Article progress revision mismatch")
            case "search":
                let results = try await api.searchLibraryEpisodes(query: "Vienna")
                try require(results.first?.id == 201, "Search result lost")
            case "libraryActionDismiss":
                let response = try await api.libraryAction("dismiss", episodeID: 201, requestID: "contract-dismiss-1")
                try require(response.action == .dismiss, "Dismiss action lost")
            case "libraryActionRestore":
                let response = try await api.libraryAction("restore", episodeID: 201, requestID: "contract-restore-1")
                try require(response.action == .restore, "Restore action lost")
            case "playedState":
                try await api.setEpisodeState(episodeID: 201, played: true, dismissed: nil)
            case "restoreState":
                try await api.setEpisodeState(episodeID: 201, played: false, dismissed: false)
            case "newsletterAddress":
                let address = try await api.newsletterAddress()
                try require(address.domain == "inbox.example.com", "Newsletter address lost")
            case "pendingNewsletters":
                _ = try await api.pendingNewsletters()
            case "consent":
                let info = try await api.setAIDataSharing(granted: true)
                try require(info.aiDataSharingConsented, "Consent update lost")
            case "clearLatest":
                try await api.clearLatest()
            case "unsubscribe":
                try await api.unsubscribe(showID: 101)
            case "stream":
                var request = URLRequest(url: AppConfiguration.apiBaseURL.appendingPathComponent("command/stream"))
                request.httpMethod = "POST"
                request.httpBody = try JSONEncoder().encode(
                    CommandRequest(
                        transcript: "which show",
                        requestID: "contract-stream-1",
                        nowPlayingEpisodeID: nil
                    )
                )
                let (streamData, _) = try await ReplayTransport(exchange, expectedBody: expectedBody).data(for: request)
                let envelopes = try String(decoding: streamData, as: UTF8.self).split(separator: "\n").map {
                    try JSONDecoder().decode(CommandStreamEnvelope.self, from: Data($0.utf8))
                }
                let results = envelopes.filter { $0.type == "result" }
                try require(results.count == 1, "Stream must contain exactly one final result")
                try require(results[0].response?.expectsReply == true, "Streamed question lost")
                try require(
                    envelopes.contains { $0.type == "assistant_delta" && $0.text != nil },
                    "Streamed speech lost"
                )
            default:
                throw ContractFailure(description: "Untested exchange: \(exchange.name)")
            }
            print("PASS current-ios: \(exchange.name)")
        }
        try require(exchanges.count >= 20, "Missing current contract exchanges")
    }
}
