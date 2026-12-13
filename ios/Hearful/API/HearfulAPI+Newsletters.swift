import Foundation

extension HearfulAPI {
    func newsletterAddress() async throws -> NewsletterAddress {
        try await send(URLRequest(url: baseURL.appendingPathComponent("newsletters/address")))
    }

    func pendingNewsletters() async throws -> [PendingNewsletter] {
        try await send(URLRequest(url: baseURL.appendingPathComponent("newsletters/pending")))
    }

    func approveNewsletter(id: Int) async throws -> Show {
        try await send(request("POST", "newsletters/\(id)/approve"))
    }

    func blockNewsletter(id: Int) async throws {
        try await perform(request("POST", "newsletters/\(id)/block"))
    }

    func signUpForNewsletter(url: URL) async throws -> NewsletterSignup {
        let request = try jsonRequest("POST", "newsletters/signups", body: ["url": url], timeout: 60)
        return try await send(request)
    }
}
