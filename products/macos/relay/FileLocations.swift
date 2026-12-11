internal import Applications
internal import Errors
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct FileLocations: Sendable {
    let home: URL
    let stateDirectory: URL

    init(home: URL, stateDirectory: URL = AppIdentity.current.state) {
        (self.home, self.stateDirectory) = (home, stateDirectory)
    }

    init(environment: [Environment.Key: String], stateDirectory: URL = AppIdentity.current.state) {
        self.init(
            home: environment["HOME"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) } ?? URL.homeDirectory,
            stateDirectory: stateDirectory,
        )
    }

    var accountsFile: URL { stateDirectory.appending(path: "accounts.json") }
    var claudePendingSwitchFile: URL { stateDirectory.appending(path: "claude-selection.json") }
    var accountsDirectory: URL { stateDirectory.appending(path: "Accounts", directoryHint: .isDirectory) }

    func accountDirectory(_ id: UUID, under accounts: URL? = nil) -> URL { (accounts ?? accountsDirectory).appending(path: id.uuidString, directoryHint: .isDirectory) }
    func claudeDirectory(_ id: UUID, under accounts: URL? = nil) -> URL { accountDirectory(id, under: accounts).appending(path: "Claude", directoryHint: .isDirectory) }
    func codexHome(_ id: UUID) -> URL { accountDirectory(id).appending(path: "Codex", directoryHint: .isDirectory) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension URL {
    func contents() throws(AccountError) -> Data? {
        do { return try self.ifPresent { try Data(contentsOf: self) } } catch { throw AccountError(subject: lastPathComponent, reason: .filesystem(error as NSError)) }
    }

    func createDirectory(permissions: FilePermissions? = nil) throws(AccountError) {
        do {
            try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true, attributes: permissions.map { permissions in [.posixPermissions: Int(permissions.rawValue)] })
        } catch { throw AccountError(subject: lastPathComponent, reason: .filesystem(error as NSError)) }
    }

    func remove() throws(AccountError) {
        do { _ = try self.ifPresent { try FileManager.default.removeItem(at: self) } } catch { throw AccountError(subject: lastPathComponent, reason: .filesystem(error as NSError)) }
    }
}

nonisolated extension Data {
    @concurrent func write(to file: URL, permissions: FilePermissions = .ownerReadWrite) async throws(AccountError) {
        try writeAtomically(to: file, permissions: permissions)
    }

    func writeAtomically(to file: URL, permissions: FilePermissions) throws(AccountError) {
        do throws(DomainError<FileReason>) {
            try file.writeAtomically(self, permissions: permissions)
        } catch {
            throw AccountError(subject: file.lastPathComponent, reason: .filesystem(error as NSError))
        }
    }
}

nonisolated extension JSONDecoder {
    func decode<Value: Decodable>(_ type: Value.Type, from data: Data, subject: String) throws(AccountError) -> Value {
        do { return try decode(type, from: data) } catch { throw AccountError(subject: subject, reason: .unreadable(error as NSError)) }
    }
}

nonisolated extension JSONEncoder {
    func encode(_ value: some Encodable, subject: String) throws(AccountError) -> Data {
        do { return try encode(value) } catch { throw AccountError(subject: subject, reason: .unreadable(error as NSError)) }
    }
}
