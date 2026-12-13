import Foundation

extension HearfulAPI {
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
}
