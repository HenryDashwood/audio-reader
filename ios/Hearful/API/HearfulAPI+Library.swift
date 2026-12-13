import Foundation

extension HearfulAPI {
    func articlePlayback(id: Int) async throws -> ArticlePlayback? {
        let url = baseURL.appendingPathComponent("episodes/\(id)/article-progress")
        do {
            let result: ArticlePlayback = try await send(URLRequest(url: url))
            guard result.episode.id == id, result.episode.audioURL == nil,
                  result.progress.isValid, result.progress.contentID == result.episode.contentID else {
                throw APIError(underlying: "Invalid article playback metadata.")
            }
            return result
        } catch let error as APIError where [404, 405, 422].contains(error.statusCode ?? 0) {
            // Earlier servers only support PUT, or text still needs extraction.
            return nil
        }
    }

    func episode(id: Int) async throws -> Episode {
        let url = baseURL.appendingPathComponent("episodes").appendingPathComponent("\(id)")
        return try await send(URLRequest(url: url))
    }

    func articleText(episodeID: Int) async throws -> EpisodeText {
        try await articleText(episodeID: episodeID, contentID: nil)
    }

    func articleText(episodeID: Int, contentID: Int?) async throws -> EpisodeText {
        var components = URLComponents(url: baseURL.appendingPathComponent("episodes/\(episodeID)/text"), resolvingAgainstBaseURL: false)!
        if let contentID { components.queryItems = [URLQueryItem(name: "content_id", value: "\(contentID)")] }
        return try await send(URLRequest(url: components.url!))
    }

    func savedArticles() async throws -> [Episode] {
        try await send(URLRequest(url: baseURL.appendingPathComponent("saved")))
    }

    func saveArticle(
        url: URL? = nil, episodeID: Int? = nil, title: String? = nil, html: String? = nil,
        savedAt: Date? = nil, contentFormat: String? = nil, replaceExisting: Bool = false,
        createIfMissing: Bool = false
    ) async throws -> Episode {
        // A distinct route makes an older backend fail visibly instead of silently
        // ignoring a replacement flag and keeping the incorrect selected version.
        var request = URLRequest(url: baseURL.appendingPathComponent(replaceExisting ? "saved/replace" : "saved"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let url: URL?
            let episode_id: Int?
            let title: String?
            let html: String?
            let saved_at: Date?
            let content_format: String?
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(Body(
            url: url, episode_id: episodeID, title: title, html: html,
            saved_at: savedAt, content_format: contentFormat))
        let originalToken = Self.tokenProvider()
        do {
            return try await send(request)
        } catch let error as APIError where replaceExisting && createIfMissing
            && error.statusCode == 404
            && error.spokenResponse == "Save this article before replacing its text."
        {
            // Only the explicit missing-save response permits creation. A missing
            // replacement route on an older server must still fail visibly.
            // Do not send private captured text to an account signed in while
            // the replacement request was in flight.
            guard Self.tokenProvider() == originalToken else { throw error }
            request.url = baseURL.appendingPathComponent("saved")
            return try await send(request)
        }
    }

    func removeSavedArticle(id: Int) async throws {
        try await perform(request("DELETE", "saved/\(id)"))
    }

    func retrySavedArticle(id: Int) async throws -> Episode {
        try await send(request("POST", "saved/\(id)/retry"))
    }

    func recentEpisodes(limit: Int = 30) async throws -> [Episode] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("episodes"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: "\(limit)")]
        return try await send(URLRequest(url: components.url!))
    }

    func clearLatest() async throws {
        try await perform(request("DELETE", "episodes"))
    }

    func shows() async throws -> [Show] {
        try await send(URLRequest(url: baseURL.appendingPathComponent("feeds")))
    }

    func episodes(showID: Int, query: String? = nil) async throws -> [Episode] {
        let url = baseURL.appendingPathComponent("feeds")
            .appendingPathComponent("\(showID)")
            .appendingPathComponent("episodes")
        guard let query, !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            return try await send(URLRequest(url: url))
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return try await send(URLRequest(url: components.url!))
    }

    private struct LibraryAction: Encodable {
        let action: String
        let episode_id: Int?
        let request_id: String
        var content_id: Int?
        var undo_request_id: String?
    }

    func libraryAction(_ action: String, episodeID: Int?, requestID: String) async throws -> CommandResponse {
        let body = LibraryAction(action: action, episode_id: episodeID, request_id: requestID)
        return try await send(jsonRequest("POST", "actions", body: body, timeout: 20))
    }

    func offlineLibraryAction(_ action: String, episodeID: Int, contentID: Int?, requestID: String, undoRequestID: String?) async throws -> CommandResponse {
        // A distinct route fails safely on older servers, which cannot bind
        // Undo to its original action or reject an obsolete article version.
        let body = LibraryAction(action: action, episode_id: episodeID, request_id: requestID,
                                 content_id: contentID, undo_request_id: undoRequestID)
        return try await send(jsonRequest("POST", "actions/offline", body: body, timeout: 10))
    }
}
