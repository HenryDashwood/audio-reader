import CryptoKit
import Foundation

// The API layer is deliberately nonisolated: it holds no mutable state and is
// called from App Intents and background tasks as well as the UI.
nonisolated protocol HearfulAPIProtocol: Sendable {
    func offlineLibraryAction(_ action: String, episodeID: Int, contentID: Int?, requestID: String, undoRequestID: String?) async throws -> CommandResponse
    func reportPodcastProgress(episodeID: Int, report: PodcastProgressReport) async throws -> PodcastProgressReceipt
    func reportArticleProgress(episodeID: Int, report: ArticleProgressReport) async throws -> ArticleProgressReceipt
    func articleText(episodeID: Int, contentID: Int?) async throws -> EpisodeText
    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?, contentID: Int?) async throws

    /// `nowPlayingEpisodeID` is what she is listening to as she speaks.
    /// Without it "mark this as played" has no referent: the backend knows
    /// her whole library and nothing about which part of it is in her ears.
    ///
    /// `traceparent` is W3C trace context, so the backend's own telemetry
    /// for this request joins the phone's rather than sitting beside it.
    /// `turns` carries what has already been said in this exchange, so an
    /// answer to a question the app asked arrives as the second half of a
    /// request rather than as an unrelated one.
    func command(
        transcript: String, nowPlayingEpisodeID: Int?, turns: [ConversationTurn],
        traceparent: String?
    ) async throws -> CommandResponse
    /// Text arrives as the model writes it, followed by the same final command
    /// result used by the non-streaming endpoint.
    nonisolated func commandStream(
        transcript: String, nowPlayingEpisodeID: Int?, turns: [ConversationTurn],
        traceparent: String?
    ) -> AsyncThrowingStream<CommandStreamEvent, Error>
    func commandStream(request: CommandRequest, traceparent: String?) -> AsyncThrowingStream<
        CommandStreamEvent, Error
    >
    func cancelCommand(requestID: String) async
    func libraryAction(_ action: String, episodeID: Int?, requestID: String) async throws -> CommandResponse
    func episode(id: Int) async throws -> Episode
    func articlePlayback(id: Int) async throws -> ArticlePlayback?
    func articleText(episodeID: Int) async throws -> EpisodeText
    func recentEpisodes(limit: Int) async throws -> [Episode]
    /// Empties Latest without deleting episodes or marking them as played.
    func clearLatest() async throws
    func shows() async throws -> [Show]
    /// One show's episodes, newest first — or the ones matching `query`.
    ///
    /// Searching happens on the backend because the app only ever holds the
    /// newest fifty, and the episode being looked for is usually older than
    /// that: a feed like In Our Time carries its archive back to 1998.
    func episodes(showID: Int, query: String?) async throws -> [Episode]
    func searchPodcasts(query: String) async throws -> [PodcastResult]
    func searchLibraryEpisodes(query: String) async throws -> [Episode]
    func searchPublicationOnWeb(query: String) async throws -> PodcastResult?
    func discoverFeeds(url: URL) async throws -> FeedDiscoveryResponse
    func previewFeed(url: URL) async throws -> FeedPreview
    func subscribe(feedURL: URL) async throws -> Show
    func unsubscribe(showID: Int) async throws
    func feedSources(showID: Int) async throws -> [FeedSource]
    func combineSource(showID: Int, sourceID: Int) async throws
    func separateSource(showID: Int, sourceID: Int) async throws
    /// Her private newsletter address, minted by the backend on first request.
    func newsletterAddress() async throws -> NewsletterAddress
    /// Senders that have written to that address and await her answer.
    func pendingNewsletters() async throws -> [PendingNewsletter]
    /// Follow a pending sender. Everything it has sent lands in Latest.
    func approveNewsletter(id: Int) async throws -> Show
    /// Refuse a pending sender for good; its mail is dropped from now on.
    func blockNewsletter(id: Int) async throws
    /// Ask a website's newsletter to send itself to her private address.
    func signUpForNewsletter(url: URL) async throws -> NewsletterSignup
    /// `authorizationCode` is Apple's single-use code, forwarded so the
    /// backend can hold something revocable for account deletion. Optional:
    /// sign-in works without it.
    func login(appleIdentityToken: String, authorizationCode: String?) async throws -> AuthResponse
    func login(googleIdentityToken: String) async throws -> AuthResponse
    func linkedIdentities() async throws -> LinkedIdentities
    func linkIdentity(provider: String, identityToken: String, authorizationCode: String?) async throws -> LinkedIdentities
    func logout() async throws
    func me() async throws -> UserInfo
    /// Records or withdraws the explicit choice required before a transcript
    /// and library context may be sent to the AI provider.
    func setAIDataSharing(granted: Bool) async throws -> UserInfo
    func deleteAccount() async throws
    /// `durationSeconds` is the audio's measured length, or nil while only
    /// the feed's claim is known.
    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?)
        async throws
    /// Files an episode: heard, put aside, or back in the list. A nil flag is
    /// left alone, so hiding one says nothing about whether she heard it.
    func setEpisodeState(episodeID: Int, played: Bool?, dismissed: Bool?) async throws
    /// One wide event describing a spoken request, including the ones that
    /// never got as far as `command`.
    func reportVoiceAttempt(_ event: [String: any Sendable], traceparent: String?) async throws
    /// A crash or hang, as the phone's own diagnostics described it.
    func reportDiagnostic(_ event: [String: any Sendable]) async throws
}

extension HearfulAPIProtocol {
    nonisolated func articlePlayback(id: Int) async throws -> ArticlePlayback? { nil }

    func offlineLibraryAction(_ action: String, episodeID: Int, contentID: Int?, requestID: String, undoRequestID: String?) async throws -> CommandResponse {
        throw APIError(underlying: "Offline filing sync is unavailable.")
    }
    func reportPodcastProgress(episodeID: Int, report: PodcastProgressReport) async throws -> PodcastProgressReceipt {
        throw APIError(underlying: "Podcast progress sync is unavailable.")
    }
    func reportArticleProgress(episodeID: Int, report: ArticleProgressReport) async throws -> ArticleProgressReceipt {
        throw APIError(underlying: "Article bookmark sync is unavailable.")
    }
    func login(googleIdentityToken: String) async throws -> AuthResponse {
        throw APIError(underlying: "Google sign-in is unavailable.")
    }
    func linkedIdentities() async throws -> LinkedIdentities {
        throw APIError(underlying: "Sign-in methods are unavailable.")
    }
    func linkIdentity(provider: String, identityToken: String, authorizationCode: String?) async throws -> LinkedIdentities {
        throw APIError(underlying: "Account linking is unavailable.")
    }
    func articleText(episodeID: Int, contentID: Int?) async throws -> EpisodeText {
        try await articleText(episodeID: episodeID)
    }
    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?, contentID: Int?) async throws {
        try await reportPosition(episodeID: episodeID, seconds: seconds, completed: completed, durationSeconds: durationSeconds)
    }

    func feedSources(showID: Int) async throws -> [FeedSource] {
        throw APIError(underlying: "Managing sources is unavailable.")
    }

    func combineSource(showID: Int, sourceID: Int) async throws {
        throw APIError(underlying: "Managing sources is unavailable.")
    }

    func separateSource(showID: Int, sourceID: Int) async throws {
        throw APIError(underlying: "Managing sources is unavailable.")
    }

    func libraryAction(_ action: String, episodeID: Int?, requestID: String) async throws -> CommandResponse {
        throw APIError(underlying: "Library actions are unavailable.")
    }

    func cancelCommand(requestID: String) async {}
    nonisolated func commandStream(request: CommandRequest, traceparent: String?) -> AsyncThrowingStream<
        CommandStreamEvent, Error
    > {
        commandStream(
            transcript: request.transcript, nowPlayingEpisodeID: request.nowPlayingEpisodeID,
            turns: request.turns, traceparent: traceparent)
    }

    nonisolated func commandStream(
        transcript: String, nowPlayingEpisodeID: Int?, turns: [ConversationTurn],
        traceparent: String?
    ) -> AsyncThrowingStream<CommandStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let response = try await command(
                        transcript: transcript, nowPlayingEpisodeID: nowPlayingEpisodeID,
                        turns: turns, traceparent: traceparent)
                    continuation.yield(.assistantDelta(response.spokenResponse))
                    continuation.yield(.result(response))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    // Keeps test doubles that do not exercise Latest source-compatible.
    func clearLatest() async throws {
        throw APIError(underlying: "Clearing Latest is not implemented by this API client")
    }

    // Keeps small test doubles source-compatible; any test that exercises the
    // choice supplies a real implementation rather than accidentally passing.
    func setAIDataSharing(granted: Bool) async throws -> UserInfo {
        throw APIError(underlying: "AI data sharing is not implemented by this API client")
    }

    func searchLibraryEpisodes(query: String) async throws -> [Episode] { [] }

    func searchPublicationOnWeb(query: String) async throws -> PodcastResult? { nil }

    func discoverFeeds(url: URL) async throws -> FeedDiscoveryResponse {
        throw APIError(underlying: "Feed discovery is not implemented by this API client")
    }

    // Newsletters are a later addition; test doubles that predate them keep
    // compiling, and any test that exercises them supplies the real thing.
    func newsletterAddress() async throws -> NewsletterAddress {
        throw APIError(underlying: "Newsletters are not implemented by this API client")
    }

    func pendingNewsletters() async throws -> [PendingNewsletter] { [] }

    func approveNewsletter(id: Int) async throws -> Show {
        throw APIError(underlying: "Newsletters are not implemented by this API client")
    }

    func blockNewsletter(id: Int) async throws {
        throw APIError(underlying: "Newsletters are not implemented by this API client")
    }

    func signUpForNewsletter(url: URL) async throws -> NewsletterSignup {
        throw APIError(underlying: "Newsletters are not implemented by this API client")
    }
}

/// Identifies the request that was rejected without putting a bearer token in a notification.
nonisolated struct RejectedSession: Sendable {
    private let url: URL
    private let fingerprint: SHA256.Digest

    init?(_ request: URLRequest) {
        guard let url = request.url, let authorization = request.value(forHTTPHeaderField: "Authorization"),
              authorization.hasPrefix("Bearer ") else { return nil }
        self.url = url
        fingerprint = SHA256.hash(data: Data(authorization.dropFirst(7).utf8))
    }

    func matches(token: String?, server: URL) -> Bool {
        guard let token else { return false }
        let prefix = server.absoluteString.hasSuffix("/") ? server.absoluteString : server.absoluteString + "/"
        return url.absoluteString.hasPrefix(prefix) && SHA256.hash(data: Data(token.utf8)) == fingerprint
    }

    static func notify(for request: URLRequest) {
        guard let rejected = Self(request) else { return }
        NotificationCenter.default.post(name: .hearfulAuthRequired, object: rejected)
    }
}

extension Notification.Name {
    /// Carries the server and credential identity of an authenticated request that returned 401.
    nonisolated static let hearfulAuthRequired = Notification.Name("hearfulAuthRequired")
    /// Posted after subscribing (or unsubscribing) so the library reloads.
    nonisolated static let hearfulSubscriptionsChanged = Notification.Name(
        "hearfulSubscriptionsChanged")
    /// Posted after an episode is marked played, put aside or restored — by
    /// swipe or by voice. Carries `EpisodeFiling.Change` in its object.
    ///
    /// A notification rather than a shared object, because the two things that
    /// have to hear about it are a list on screen and the position reporter,
    /// which is owned by the auth controller and reachable from neither.
    nonisolated static let hearfulEpisodeFiled = Notification.Name("hearfulEpisodeFiled")
    /// Posted after Settings changes the API endpoint. Live clients switch on
    /// their next request; visible list screens rebuild so that request happens
    /// immediately instead of leaving an old offline result on screen.
    nonisolated static let hearfulServerChanged = Notification.Name("hearfulServerChanged")
}

/// The one thing HearfulAPI needs from the network. Injecting this rather than
/// a URLSession keeps tests free of global stubbing state, which matters
/// because the test runner executes them in parallel.
nonisolated protocol DataTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: DataTransport {}

nonisolated struct HearfulAPI: HearfulAPIProtocol {
    private let fixedBaseURL: URL?
    /// A live client resolves this before each request, so changing away from
    /// a development server does not require every screen and singleton to be
    /// reconstructed first. Tests and special-purpose clients pass a fixed
    /// URL through the existing initializer.
    var baseURL: URL { fixedBaseURL ?? Self.requestServer ?? AppConfiguration.apiBaseURL }

    @TaskLocal private static var requestServer: URL?

    /// A confirmed account action keeps its original destination and credential through suspension.
    struct RequestSession {
        let server: URL
        let token: String?

        init(server: URL = AppConfiguration.apiBaseURL, token: String? = HearfulAPI.tokenProvider()) {
            self.server = server
            self.token = token
        }

        var scope: String? { ShortcutScope.forToken(token, server: server) }

        nonisolated(nonsending) func perform<Value>(
            _ operation: nonisolated(nonsending) () async throws -> Value
        ) async rethrows -> Value {
            try await HearfulAPI.$requestServer.withValue(server) {
                try await HearfulAPI.$tokenProvider.withValue({ token }, operation: operation)
            }
        }
    }
    let transport: DataTransport

    /// Live clients read the shared Keychain session. Overrides are scoped to
    /// the current task and its children, so parallel tests cannot change
    /// another request's credentials or invalidate its account fingerprint.
    @TaskLocal static var tokenProvider: @Sendable () -> String? = {
        KeychainTokenStore.token
    }

    init(transport: DataTransport = URLSession.shared) {
        fixedBaseURL = nil
        self.transport = transport
    }

    init(baseURL: URL, transport: DataTransport = URLSession.shared) {
        fixedBaseURL = baseURL
        self.transport = transport
    }

    func command(
        transcript: String, nowPlayingEpisodeID: Int? = nil, turns: [ConversationTurn] = [],
        traceparent: String? = nil
    ) async throws -> CommandResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("command"))
        request.setValue(traceparent, forHTTPHeaderField: "traceparent")
        request.httpMethod = "POST"
        // Finding an unknown blog's feed is deliberately slow and thorough on
        // the backend (web search, verification); the default 60s would give
        // up on exactly the requests that need the time.
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            CommandRequest(
                transcript: transcript,
                nowPlayingEpisodeID: nowPlayingEpisodeID,
                turns: turns,
                country: Self.countryCode))
        return try await send(request)
    }

    nonisolated func commandStream(
        transcript: String, nowPlayingEpisodeID: Int? = nil,
        turns: [ConversationTurn] = [], traceparent: String? = nil
    ) -> AsyncThrowingStream<CommandStreamEvent, Error> {
        commandStream(
            request: CommandRequest(
                transcript: transcript, nowPlayingEpisodeID: nowPlayingEpisodeID, turns: turns,
                country: Self.countryCode), traceparent: traceparent)
    }

    nonisolated func commandStream(request command: CommandRequest, traceparent: String?)
        -> AsyncThrowingStream<CommandStreamEvent, Error>
    {
        let transcript = command.transcript
        let nowPlayingEpisodeID = command.nowPlayingEpisodeID
        let turns = command.turns
        guard let session = transport as? URLSession else {
            return fallbackCommandStream(
                transcript: transcript, nowPlayingEpisodeID: nowPlayingEpisodeID,
                turns: turns, traceparent: traceparent)
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = URLRequest(url: baseURL.appendingPathComponent("command/stream"))
                    request.httpMethod = "POST"
                    request.timeoutInterval = 300
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue(traceparent, forHTTPHeaderField: "traceparent")
                    if let token = Self.tokenProvider() {
                        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    }
                    var body = command
                    body.country = body.country ?? Self.countryCode
                    request.httpBody = try JSONEncoder().encode(body)

                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw APIError(underlying: "response was not HTTP")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var data = Data()
                        for try await byte in bytes { data.append(byte) }
                        if http.statusCode == 401 {
                            RejectedSession.notify(for: request)
                        }
                        throw APIError(
                            spokenResponse: Self.spokenResponse(from: data)
                                ?? APIError.genericSpokenResponse,
                            underlying: "HTTP \(http.statusCode)",
                            isAuthFailure: http.statusCode == 401)
                    }

                    for try await line in bytes.lines where !line.isEmpty {
                        let envelope = try Self.decoder.decode(
                            CommandStreamEnvelope.self, from: Data(line.utf8))
                        switch envelope.type {
                        case "assistant_delta":
                            if let text = envelope.text { continuation.yield(.assistantDelta(text)) }
                        case "result":
                            guard let response = envelope.response else {
                                throw APIError(underlying: "stream result was empty")
                            }
                            continuation.yield(.result(response))
                        case "error":
                            throw APIError(
                                spokenResponse: envelope.spokenResponse
                                    ?? APIError.genericSpokenResponse,
                                underlying: "streamed command failed")
                        default:
                            continue
                        }
                    }
                    continuation.finish()
                } catch let error as APIError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(
                        throwing: APIError(
                            spokenResponse:
                                "I cannot reach the internet right now. Please try again shortly.",
                            underlying: error.localizedDescription))
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    nonisolated private func fallbackCommandStream(
        transcript: String, nowPlayingEpisodeID: Int?, turns: [ConversationTurn],
        traceparent: String?
    ) -> AsyncThrowingStream<CommandStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let response = try await command(
                        transcript: transcript, nowPlayingEpisodeID: nowPlayingEpisodeID,
                        turns: turns, traceparent: traceparent)
                    continuation.yield(.assistantDelta(response.spokenResponse))
                    continuation.yield(.result(response))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    func cancelCommand(requestID: String) async {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("command").appendingPathComponent(requestID))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        struct Outcome: Decodable { let status: String }
        let _: Outcome? = try? await send(request)
    }

    func reportVoiceAttempt(_ event: [String: any Sendable], traceparent: String?) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("events/voice"))
        request.setValue(traceparent, forHTTPHeaderField: "traceparent")
        request.httpMethod = "POST"
        // Short, and deliberately shorter than a command's. This is a record of
        // something already over; it must never be what she is waiting on.
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: event)
        try await perform(request)
    }

    func reportDiagnostic(_ event: [String: any Sendable]) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("events/diagnostic"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: event)
        try await perform(request)
    }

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
        var request = URLRequest(url: baseURL.appendingPathComponent("saved/\(id)"))
        request.httpMethod = "DELETE"
        try await perform(request)
    }

    func retrySavedArticle(id: Int) async throws -> Episode {
        var request = URLRequest(url: baseURL.appendingPathComponent("saved/\(id)/retry"))
        request.httpMethod = "POST"
        return try await send(request)
    }

    func recentEpisodes(limit: Int = 30) async throws -> [Episode] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("episodes"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: "\(limit)")]
        return try await send(URLRequest(url: components.url!))
    }

    func clearLatest() async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("episodes"))
        request.httpMethod = "DELETE"
        try await perform(request)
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
        var request = URLRequest(url: baseURL.appendingPathComponent("search/publications"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["query": query])
        return try await send(request)
    }

    func discoverFeeds(url: URL) async throws -> FeedDiscoveryResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("feeds/discover"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["url": url])
        return try await send(request)
    }

    func previewFeed(url: URL) async throws -> FeedPreview {
        var request = URLRequest(url: baseURL.appendingPathComponent("feeds/preview"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["url": url])
        return try await send(request)
    }

    func subscribe(feedURL: URL) async throws -> Show {
        var request = URLRequest(url: baseURL.appendingPathComponent("feeds"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["url": feedURL])
        return try await send(request)
    }

    func unsubscribe(showID: Int) async throws {
        let url = baseURL.appendingPathComponent("feeds").appendingPathComponent("\(showID)")
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        try await perform(request)
    }

    func feedSources(showID: Int) async throws -> [FeedSource] {
        try await send(URLRequest(url: baseURL.appendingPathComponent("feeds/\(showID)/sources")))
    }

    func combineSource(showID: Int, sourceID: Int) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("feeds/\(showID)/sources/\(sourceID)"))
        request.httpMethod = "PUT"
        try await perform(request)
    }

    func separateSource(showID: Int, sourceID: Int) async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("feeds/\(showID)/sources/\(sourceID)"))
        request.httpMethod = "DELETE"
        try await perform(request)
    }

    func newsletterAddress() async throws -> NewsletterAddress {
        try await send(URLRequest(url: baseURL.appendingPathComponent("newsletters/address")))
    }

    func pendingNewsletters() async throws -> [PendingNewsletter] {
        try await send(URLRequest(url: baseURL.appendingPathComponent("newsletters/pending")))
    }

    func approveNewsletter(id: Int) async throws -> Show {
        let url = baseURL.appendingPathComponent("newsletters")
            .appendingPathComponent("\(id)")
            .appendingPathComponent("approve")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        return try await send(request)
    }

    func blockNewsletter(id: Int) async throws {
        let url = baseURL.appendingPathComponent("newsletters")
            .appendingPathComponent("\(id)")
            .appendingPathComponent("block")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        try await perform(request)
    }

    func signUpForNewsletter(url: URL) async throws -> NewsletterSignup {
        var request = URLRequest(url: baseURL.appendingPathComponent("newsletters/signups"))
        request.httpMethod = "POST"
        // The backend fetches the site and posts to its form; the default
        // sixty seconds is fine, but not the thirty used for discovery.
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["url": url])
        return try await send(request)
    }

    func login(appleIdentityToken: String, authorizationCode: String?) async throws -> AuthResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("auth/apple"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["identity_token": appleIdentityToken]
        if let authorizationCode {
            body["authorization_code"] = authorizationCode
        }
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    func logout() async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("auth/logout"))
        request.httpMethod = "POST"
        try await perform(request)
    }

    func login(googleIdentityToken: String) async throws -> AuthResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("auth/google"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["identity_token": googleIdentityToken])
        return try await send(request)
    }

    func linkedIdentities() async throws -> LinkedIdentities {
        try await send(URLRequest(url: baseURL.appendingPathComponent("me/identities")))
    }

    func linkIdentity(provider: String, identityToken: String, authorizationCode: String?) async throws -> LinkedIdentities {
        guard ["apple", "google"].contains(provider) else { throw APIError(underlying: "Unknown sign-in provider") }
        var request = URLRequest(url: baseURL.appendingPathComponent("me/identities/\(provider)"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["identity_token": identityToken]
        if let authorizationCode { body["authorization_code"] = authorizationCode }
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request)
    }

    func libraryAction(_ action: String, episodeID: Int?, requestID: String) async throws -> CommandResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("actions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let action: String
            let episode_id: Int?
            let request_id: String
        }
        request.httpBody = try JSONEncoder().encode(
            Body(action: action, episode_id: episodeID, request_id: requestID))
        return try await send(request)
    }

    func offlineLibraryAction(_ action: String, episodeID: Int, contentID: Int?, requestID: String, undoRequestID: String?) async throws -> CommandResponse {
        // A distinct route fails safely on older servers, which cannot bind
        // Undo to its original action or reject an obsolete article version.
        var request = URLRequest(url: baseURL.appendingPathComponent("actions/offline"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Body: Encodable {
            let action: String
            let episode_id: Int
            let content_id: Int?
            let request_id: String
            let undo_request_id: String?
        }
        request.httpBody = try JSONEncoder().encode(Body(action: action, episode_id: episodeID,
            content_id: contentID, request_id: requestID, undo_request_id: undoRequestID))
        return try await send(request)
    }

    func me() async throws -> UserInfo {
        try await send(URLRequest(url: baseURL.appendingPathComponent("me")))
    }

    func setAIDataSharing(granted: Bool) async throws -> UserInfo {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("me/ai-data-sharing"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["granted": granted])
        return try await send(request)
    }

    func deleteAccount() async throws {
        var request = URLRequest(url: baseURL.appendingPathComponent("me"))
        request.httpMethod = "DELETE"
        try await perform(request)
    }

    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?) async throws {
        try await reportPosition(episodeID: episodeID, seconds: seconds, completed: completed, durationSeconds: durationSeconds, contentID: nil)
    }

    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?, contentID: Int?) async throws {
        let url = baseURL.appendingPathComponent("episodes")
            .appendingPathComponent("\(episodeID)")
            .appendingPathComponent("position")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            PositionUpdate(
                contentID: contentID, positionSeconds: seconds, completed: completed, durationSeconds: durationSeconds))
        try await perform(request)
    }

    func reportPodcastProgress(episodeID: Int, report: PodcastProgressReport) async throws -> PodcastProgressReceipt {
        guard episodeID > 0, report.isValid else { throw APIError(underlying: "Invalid podcast position") }
        var request = URLRequest(url: baseURL.appendingPathComponent("episodes/\(episodeID)/progress"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(report)
        let receipt: PodcastProgressReceipt = try await send(request)
        guard receipt.episode.id == episodeID, receipt.episode.audioURL != nil,
              receipt.episode.progressRevision.map(isProgressToken) == true, isProgressToken(receipt.acceptedRevision)
        else { throw APIError(underlying: "The podcast position reply could not be confirmed") }
        return receipt
    }

    func reportArticleProgress(episodeID: Int, report: ArticleProgressReport) async throws -> ArticleProgressReceipt {
        guard episodeID > 0, report.isValid else {
            throw APIError(underlying: "The article bookmark is invalid.")
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("episodes/\(episodeID)/article-progress"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(report)
        let receipt: ArticleProgressReceipt = try await send(request)
        guard receipt.episode.id == episodeID, receipt.episode.audioURL == nil,
            receipt.progress.isValid, isProgressToken(receipt.acceptedRevision) else {
            throw APIError(underlying: "The article progress reply could not be confirmed.")
        }
        return receipt
    }

    func setEpisodeState(episodeID: Int, played: Bool?, dismissed: Bool?) async throws {
        let url = baseURL.appendingPathComponent("episodes")
            .appendingPathComponent("\(episodeID)")
            .appendingPathComponent("state")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            EpisodeStateUpdate(played: played, dismissed: dismissed))
        try await perform(request)
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await perform(request)
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw APIError(underlying: "could not decode response: \(error)")
        }
    }

    @discardableResult
    private func perform(_ request: URLRequest) async throws -> Data {
        var request = request
        if let token = Self.tokenProvider() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            throw APIError(
                spokenResponse: "I cannot reach the internet right now. Please try again shortly.",
                underlying: error.localizedDescription, isConnectionFailure: true)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError(underlying: "response was not HTTP")
        }
        if http.statusCode == 401 {
            RejectedSession.notify(for: request)
            throw APIError(
                spokenResponse: Self.spokenResponse(from: data)
                    ?? "Please open Magpie and sign in.",
                underlying: "HTTP 401",
                isAuthFailure: true, statusCode: 401)
        }
        guard (200..<300).contains(http.statusCode) else {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            throw APIError(
                // Prefer the sentence the backend wrote; fall back to a generic one.
                spokenResponse: Self.spokenResponse(from: data) ?? APIError.genericSpokenResponse,
                underlying: "HTTP \(http.statusCode)", statusCode: http.statusCode,
                retryAfter: retryAfter.flatMap { $0 > 0 ? TimeInterval($0) : nil })
        }
        return data
    }

    private static func spokenResponse(from data: Data) -> String? {
        if let spoken = try? JSONDecoder().decode(ErrorEnvelope.self, from: data).detail?.spokenResponse {
            return spoken
        }
        // Saved-article routes use FastAPI's plain string detail for actionable
        // errors, including the explicit response that permits a first save.
        struct PlainError: Decodable { let detail: String }
        return try? JSONDecoder().decode(PlainError.self, from: data).detail
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            // The backend emits both plain and fractional-second timestamps
            // depending on what the feed provided, so accept either.
            for formatter in [fractionalFormatter, plainFormatter] {
                if let date = formatter.date(from: text) { return date }
            }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "unparsable date: \(text)"))
        }
        return decoder
    }()

    // nonisolated(unsafe) is honest here: ISO8601DateFormatter is documented
    // thread-safe (unlike DateFormatter), the compiler just cannot know that.
    private nonisolated(unsafe) static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // Same ISO8601DateFormatter thread-safety guarantee as fractionalFormatter above.
    private nonisolated(unsafe) static let plainFormatter = ISO8601DateFormatter()

    private static var countryCode: String? {
        Locale.current.region?.identifier
    }
}
