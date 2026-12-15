internal import Applications
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct FileLocations: Sendable {
    let home: URL
    let stateDirectory: URL

    init(home: URL, stateDirectory: URL = AppIdentity.current.state) { (self.home, self.stateDirectory) = (home, stateDirectory) }

    init(environment: [Environment.Key: String], stateDirectory: URL = AppIdentity.current.state) {
        self.init(home: environment["HOME"].flatMap { value in value.isEmpty ? nil : URL(filePath: value, directoryHint: .isDirectory) } ?? URL.homeDirectory, stateDirectory: stateDirectory)
    }

    var accountsFile: URL { stateDirectory.appending(path: "accounts.json") }
    var claudePendingSwitchFile: URL { stateDirectory.appending(path: "claude-selection.json") }
    var accountsDirectory: URL { stateDirectory.appending(path: "Accounts", directoryHint: .isDirectory) }

    func accountDirectory(_ id: UUID, under accounts: URL? = nil) -> URL { (accounts ?? accountsDirectory).appending(path: id.uuidString, directoryHint: .isDirectory) }
    func claudeDirectory(_ id: UUID, under accounts: URL? = nil) -> URL { accountDirectory(id, under: accounts).appending(path: "Claude", directoryHint: .isDirectory) }
    func codexHome(_ id: UUID) -> URL { accountDirectory(id).appending(path: "Codex", directoryHint: .isDirectory) }
    func antigravityHome(_ id: UUID) -> URL { accountDirectory(id).appending(path: "Antigravity", directoryHint: .isDirectory) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension URL {
    func contents() throws(AccountError) -> Data? { try AccountError.catching(as: AccountError.Reason.file) { () throws(FileError) in try FileError.ifPresent(self) { try Data(contentsOf: self) } } }

    func createDirectory(permissions: FilePermissions? = nil) throws(AccountError) {
        try AccountError.catching {
            try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true, attributes: permissions.map { permissions in [.posixPermissions: Int(permissions.rawValue)] })
        }
    }

    func remove() throws(AccountError) {
        _ = try AccountError.catching(as: AccountError.Reason.file) { () throws(FileError) in try FileError.ifPresent(self) { try FileManager.default.removeItem(at: self) } }
    }
}

nonisolated extension Data {
    @concurrent func write(to file: URL, permissions: FilePermissions = .ownerReadWrite) async throws(AccountError) { try writeAtomically(to: file, permissions: permissions) }

    func writeAtomically(to file: URL, permissions: FilePermissions) throws(AccountError) {
        try AccountError.catching(as: AccountError.Reason.file) { () throws(FileError) in try file.writeAtomically(self, permissions: permissions) }
    }
}
