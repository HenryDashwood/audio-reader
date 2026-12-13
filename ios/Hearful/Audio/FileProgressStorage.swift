import Foundation

nonisolated protocol ProgressEntry: Codable, Sendable {
    var episodeID: Int { get }
    var isValid: Bool { get }
}

/// Account-scoped journals are excluded from backup. Preserve malformed files
/// so a read failure never silently discards filing guards.
@MainActor
class FileProgressStorage<Entry: ProgressEntry> {
    let directory: URL
    private struct Envelope: Codable {
        let schema: Int
        let owner: String
        let entries: [Entry]
    }
    init(directory: URL) {
        self.directory = directory
    }
    private func file(_ owner: String) throws -> URL {
        guard isProgressToken(owner) else { throw CocoaError(.fileReadCorruptFile) }
        return directory.appending(path: owner + ".json")
    }
    func read(owner: String) throws -> [Entry] {
        let url = try file(owner)
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        let value = try JSONDecoder().decode(Envelope.self, from: data)
        guard value.schema == 1, value.owner == owner, value.entries.allSatisfy(\.isValid),
            Set(value.entries.map(\.episodeID)).count == value.entries.count
        else { throw CocoaError(.fileReadCorruptFile) }
        return value.entries
    }
    func write(owner: String, entries: [Entry]) throws {
        let url = try file(owner)
        guard entries.allSatisfy(\.isValid), Set(entries.map(\.episodeID)).count == entries.count
        else { throw CocoaError(.fileWriteUnknown) }
        if entries.isEmpty {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var excluded = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        let data = try JSONEncoder().encode(Envelope(schema: 1, owner: owner, entries: entries))
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    func clearAll() throws {
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile { }
    }
}
