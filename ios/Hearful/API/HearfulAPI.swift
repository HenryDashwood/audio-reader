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

    func request(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        return request
    }

    func jsonRequest(_ method: String, _ path: String, body: some Encodable,
                     timeout: TimeInterval = 60) throws -> URLRequest {
        var request = request(method, path)
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await perform(request)
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw APIError(underlying: "could not decode response: \(error)")
        }
    }

    @discardableResult
    func perform(_ request: URLRequest) async throws -> Data {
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

    static func spokenResponse(from data: Data) -> String? {
        if let spoken = try? JSONDecoder().decode(ErrorEnvelope.self, from: data).detail?.spokenResponse {
            return spoken
        }
        // Saved-article routes use FastAPI's plain string detail for actionable
        // errors, including the explicit response that permits a first save.
        struct PlainError: Decodable { let detail: String }
        return try? JSONDecoder().decode(PlainError.self, from: data).detail
    }

    static let decoder: JSONDecoder = {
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

    static var countryCode: String? {
        Locale.current.region?.identifier
    }
}
