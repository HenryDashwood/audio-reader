import Foundation

extension HearfulAPI {
    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?) async throws {
        try await reportPosition(episodeID: episodeID, seconds: seconds, completed: completed, durationSeconds: durationSeconds, contentID: nil)
    }

    func reportPosition(episodeID: Int, seconds: Double, completed: Bool, durationSeconds: Int?, contentID: Int?) async throws {
        let request = try jsonRequest("PUT", "episodes/\(episodeID)/position", body:
            PositionUpdate(
                contentID: contentID, positionSeconds: seconds, completed: completed, durationSeconds: durationSeconds))
        try await perform(request)
    }

    func reportPodcastProgress(episodeID: Int, report: PodcastProgressReport) async throws -> PodcastProgressReceipt {
        guard episodeID > 0, report.isValid else { throw APIError(underlying: "Invalid podcast position") }
        let request = try jsonRequest("PUT", "episodes/\(episodeID)/progress", body: report, timeout: 10)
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
        let request = try jsonRequest("PUT", "episodes/\(episodeID)/article-progress", body: report)
        let receipt: ArticleProgressReceipt = try await send(request)
        guard receipt.episode.id == episodeID, receipt.episode.audioURL == nil,
            receipt.progress.isValid, isProgressToken(receipt.acceptedRevision) else {
            throw APIError(underlying: "The article progress reply could not be confirmed.")
        }
        return receipt
    }

    func setEpisodeState(episodeID: Int, played: Bool?, dismissed: Bool?) async throws {
        let request = try jsonRequest("PUT", "episodes/\(episodeID)/state", body:
            EpisodeStateUpdate(played: played, dismissed: dismissed))
        try await perform(request)
    }
}
