import Foundation
import Testing
@testable import Hearful

private actor RecentArticleTransport: DataTransport {
    private(set) var ids: [Int] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        #expect(!request.allowsCellularAccess && !request.allowsExpensiveNetworkAccess && !request.allowsConstrainedNetworkAccess)
        let url = try #require(request.url)
        let id = try #require(Int(url.deletingLastPathComponent().lastPathComponent))
        ids.append(id)
        let text = EpisodeText(episodeID: id, title: "Story", text: "Three short words", wordCount: id == 1 ? nil : 3)
        return (try JSONEncoder().encode(text), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor
struct RecentArticleDownloadTests {
    @Test func automaticCopiesAreBoundedAndCannotReplaceSavedText() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = OfflineCache(directory: directory)
        let transport = RecentArticleTransport()
        let api = HearfulAPI(baseURL: URL(string: "https://example.invalid")!, transport: transport)
        let rows = (1...8).map {
            Episode(id: $0, title: "Story", description: nil, audioURL: nil, durationSeconds: nil,
                    publishedAt: nil, link: nil, completed: $0 == 2, hasText: true)
        }
        #expect(cache.saveArticle(EpisodeText(episodeID: 3, title: "Local", text: "Keep me")))
        await RecentArticleDownloads.prepare(rows, cache: cache, api: api) { false }
        #expect(await transport.ids.isEmpty)
        await RecentArticleDownloads.prepare(rows, cache: cache, api: api) { true }
        #expect(await transport.ids == [1, 4, 5, 6])
        #expect(cache.article(episodeID: 1) == nil)
        #expect(cache.article(episodeID: 4)?.text == "Three short words")
        #expect(cache.article(episodeID: 4, contentID: 12) == nil)
        #expect(cache.article(episodeID: 5, retainAutomatic: true) != nil)
        await RecentArticleDownloads.prepare([rows[7]], cache: cache, api: api) { true }
        #expect(cache.article(episodeID: 4) == nil)
        #expect(cache.article(episodeID: 5) != nil)
        #expect(cache.article(episodeID: 3)?.text == "Keep me")
    }
}
