import CryptoKit
import Foundation

// Only device/UI dependencies are replaced. The live Swift HTTP client, JSON
// models, progress types, and request encoders under ios/Hearful/API/ compile
// directly without modification.
nonisolated enum AppConfiguration {
    static let apiBaseURL = URL(string: "https://compatibility.invalid")!
}

nonisolated enum KeychainTokenStore {
    static let token: String? = "compatibility-test"
}

nonisolated enum EpisodeFiling {
    case played, dismissed, restored
}

nonisolated enum ArticleScript {
    static func textVersion(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum ShortcutScope {
    static func forToken(_ token: String?, server: URL = AppConfiguration.apiBaseURL) -> String? {
        guard let token else { return nil }
        let value = server.absoluteString + ":" + token
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
