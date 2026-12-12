package import Errors
package import Foundation
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package struct AtomicJournal<Entry: Codable & Sendable>: Sendable {
    // --- [STATE]

    package let path: FilePath
    package let permissions: FilePermissions
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package var url: URL { path.url }

    package init(path: FilePath, encoder: JSONEncoder, decoder: JSONDecoder, permissions: FilePermissions = .ownerReadWrite) {
        self.path = path
        self.permissions = permissions
        self.encoder = encoder
        self.decoder = decoder
    }

    package init(url: URL, encoder: JSONEncoder, decoder: JSONDecoder, permissions: FilePermissions = .ownerReadWrite) {
        self.init(path: url.filePath, encoder: encoder, decoder: decoder, permissions: permissions)
    }

    // --- [OPERATIONS]

    package func load() throws(DomainError<FileReason>) -> [Entry] {
        let target = url
        guard let data = try DomainError<FileReason>.ifPresent(target, { try Data(contentsOf: target) }) else { return [] }
        return try DomainError<FileReason>.catching(subject: target.path(percentEncoded: false)) { try decoder.decode([Entry].self, from: data) }
    }

    package func save(_ entries: [Entry]) throws(DomainError<FileReason>) {
        let target = url
        try DomainError<FileReason>.catching(subject: target.path(percentEncoded: false)) { try target.writeAtomically(encoder.encode(entries), permissions: permissions) }
    }

    package func remove() throws(DomainError<FileReason>) {
        let target = url
        _ = try DomainError<FileReason>.ifPresent(target) { try FileManager.default.removeItem(at: target) }
    }
}
