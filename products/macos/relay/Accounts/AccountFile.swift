internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

final class AccountFile {
    private nonisolated struct Contents: Codable, Equatable, Sendable {
        let records: IdentifiedArrayOf<AccountRecord>
        let directory: URL?
    }

    var directory: URL?
    private let file: JSONFile<Contents>
    private var saved: Contents?
    private let writes = AsyncLock()

    init(_ url: URL) { file = JSONFile(url, encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])) }

    func load() throws(AccountError) -> IdentifiedArrayOf<AccountRecord> {
        saved = try AccountError.catching { try file.read() }
        directory = saved?.directory
        return saved?.records ?? []
    }

    func save(_ records: () -> IdentifiedArrayOf<AccountRecord>?, publishing publish: () -> Void = {}) async throws(AccountError) {
        try await withTaskCancellationShield { () async throws(AccountError) in
            try await writes.withLock { () async throws(AccountError) in
                switch records().map({ Contents(records: $0, directory: directory) }) {
                case nil: return
                case saved: break
                case let contents?:
                    try await write(contents)
                    saved = contents
                }
                publish()
            }
        }
    }

    @concurrent private nonisolated func write(_ contents: Contents) async throws(AccountError) { try AccountError.catching { try file.write(contents) } }
}
