internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct FileLocations: Sendable {
    let home: URL
    let stateDirectory: URL
    let xdgStateDirectory: URL

    init(state: URL, environment: [Environment.Key: String] = [:]) {
        (stateDirectory, home) = (state, environment.directory("HOME") ?? .homeDirectory)
        xdgStateDirectory = environment.directory("XDG_STATE_HOME") ?? home.appending(components: ".local", "state", directoryHint: .isDirectory)
    }

    var accountsFile: URL { stateDirectory.appending(path: "accounts.json") }
    var accountsDirectory: URL { stateDirectory.appending(path: "Accounts", directoryHint: .isDirectory) }
    var colabActiveFile: URL { xdgStateDirectory.appending(components: "colab", "adc.json", directoryHint: .notDirectory) }

    func accountDirectory(_ id: UUID, under accounts: URL? = nil) -> URL { (accounts ?? accountsDirectory).appending(path: id.uuidString, directoryHint: .isDirectory) }
    func claudeDirectory(_ id: UUID, under accounts: URL? = nil) -> URL { accountDirectory(id, under: accounts).appending(path: "Claude", directoryHint: .isDirectory) }
    func codexHome(_ id: UUID) -> URL { accountDirectory(id).appending(path: "Codex", directoryHint: .isDirectory) }
    func antigravityHome(_ id: UUID) -> URL { accountDirectory(id).appending(path: "Antigravity", directoryHint: .isDirectory) }
    func colabFile(_ id: UUID) -> URL { accountDirectory(id).appending(components: "Colab", "adc.json", directoryHint: .notDirectory) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension [Environment.Key: String] {
    func directory(_ key: Environment.Key) -> URL? { self[key].flatMap { path in path.isEmpty ? nil : URL(filePath: path, directoryHint: .isDirectory) } }
}

nonisolated extension URL {
    func contents() throws(AccountError) -> Data? { try AccountError.catching { try FileError.ifPresent(self) { try Data(contentsOf: self) } } }

    func createDirectory(permissions: FilePermissions? = nil) throws(AccountError) {
        try AccountError.catching {
            try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true, attributes: permissions.map { permissions in [.posixPermissions: Int(permissions.rawValue)] })
        }
    }

    @discardableResult func remove() throws(AccountError) -> Bool { try AccountError.catching { try FileError.ifPresent(self) { try FileManager.default.removeItem(at: self) } != nil } }

    @concurrent func write(_ data: Data, permissions: FilePermissions = .ownerReadWrite) async throws(AccountError) {
        try AccountError.catching { try writeAtomically(data, permissions: permissions) }
    }
}
