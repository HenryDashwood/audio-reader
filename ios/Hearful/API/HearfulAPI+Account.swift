import Foundation

extension HearfulAPI {
    func login(appleIdentityToken: String, authorizationCode: String?) async throws -> AuthResponse {
        var body = ["identity_token": appleIdentityToken]
        if let authorizationCode {
            body["authorization_code"] = authorizationCode
        }
        let request = try jsonRequest("POST", "auth/apple", body: body)
        return try await send(request)
    }

    func logout() async throws {
        try await perform(request("POST", "auth/logout"))
    }

    func login(googleIdentityToken: String) async throws -> AuthResponse {
        let request = try jsonRequest("POST", "auth/google", body: ["identity_token": googleIdentityToken])
        return try await send(request)
    }

    func linkedIdentities() async throws -> LinkedIdentities {
        try await send(URLRequest(url: baseURL.appendingPathComponent("me/identities")))
    }

    func linkIdentity(provider: String, identityToken: String, authorizationCode: String?) async throws -> LinkedIdentities {
        guard ["apple", "google"].contains(provider) else { throw APIError(underlying: "Unknown sign-in provider") }
        var body = ["identity_token": identityToken]
        if let authorizationCode { body["authorization_code"] = authorizationCode }
        let request = try jsonRequest("POST", "me/identities/\(provider)", body: body)
        return try await send(request)
    }

    func me() async throws -> UserInfo {
        try await send(URLRequest(url: baseURL.appendingPathComponent("me")))
    }

    func setAIDataSharing(granted: Bool) async throws -> UserInfo {
        let request = try jsonRequest("PUT", "me/ai-data-sharing", body: ["granted": granted])
        return try await send(request)
    }

    func deleteAccount() async throws {
        try await perform(request("DELETE", "me"))
    }
}
