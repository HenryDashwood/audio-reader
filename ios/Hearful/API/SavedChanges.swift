import Foundation

/// The server treats saving and removing a bookmark as setting its membership.
/// Keep the last intent per episode, including a removal after a lost save reply.
struct SavedChanges {
    struct Change: Codable {
        var id = UUID()
        var episode: Episode
        let save: Bool
    }

    private struct Journal: Codable {
        let account: CaptureInbox.Account
        let entries: [Change]
    }

    let cache: OfflineCache
    let account: CaptureInbox.Account
    private var file: URL { cache.directory.appending(path: "saved-changes.json") }

    func read() throws -> [Change] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        guard journal.account == account else { throw CaptureInbox.InboxError.signedOut }
        return journal.entries
    }

    func write(_ changes: [Change]) throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(Journal(account: account, entries: changes))
        try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func applying(_ changes: [Change], to rows: [Episode]) -> [Episode] {
        var result = rows
        for change in changes {
            result.removeAll { $0.id == change.episode.id }
            if change.save { result.insert(change.episode, at: 0) }
        }
        return result
    }
}
