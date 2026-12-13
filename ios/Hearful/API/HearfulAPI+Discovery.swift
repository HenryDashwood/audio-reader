import Foundation

extension HearfulAPI {
    func searchPodcasts(query: String) async throws -> [PodcastResult] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("search/podcasts"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        if let country = Self.countryCode {
            components.queryItems?.append(URLQueryItem(name: "country", value: country))
        }
        return try await send(URLRequest(url: components.url!))
    }

    func searchLibraryEpisodes(query: String) async throws -> [Episode] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("search/episodes"),
            resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return try await send(URLRequest(url: components.url!))
    }

    func searchPublicationOnWeb(query: String) async throws -> PodcastResult? {
        let request = try jsonRequest("POST", "search/publications", body: ["query": query])
        return try await send(request)
    }

    func discoverFeeds(url: URL) async throws -> FeedDiscoveryResponse {
        let request = try jsonRequest("POST", "feeds/discover", body: ["url": url], timeout: 30)
        return try await send(request)
    }

    func previewFeed(url: URL) async throws -> FeedPreview {
        let request = try jsonRequest("POST", "feeds/preview", body: ["url": url])
        return try await send(request)
    }

    func subscribe(feedURL: URL) async throws -> Show {
        let request = try jsonRequest("POST", "feeds", body: ["url": feedURL])
        return try await send(request)
    }

    func unsubscribe(showID: Int) async throws {
        try await perform(request("DELETE", "feeds/\(showID)"))
    }

    func feedSources(showID: Int) async throws -> [FeedSource] {
        try await send(URLRequest(url: baseURL.appendingPathComponent("feeds/\(showID)/sources")))
    }

    func combineSource(showID: Int, sourceID: Int) async throws {
        try await perform(request("PUT", "feeds/\(showID)/sources/\(sourceID)"))
    }

    func separateSource(showID: Int, sourceID: Int) async throws {
        try await perform(request("DELETE", "feeds/\(showID)/sources/\(sourceID)"))
    }
}
