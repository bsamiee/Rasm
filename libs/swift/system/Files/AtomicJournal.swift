internal import Darwin
public import Encoding
public import Foundation
public import System

// --- [SERVICES] ------------------------------------------------------------------------

public struct AtomicJournal<Entry: Codable & Sendable>: Sendable {
    // --- [STATE]

    public let url: URL
    public let permissions: FilePermissions
    public let durability: URL.ReplacementDurability
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    package var path: FilePath { url.filePath }

    public init(path: FilePath, encoder: JSONEncoder, decoder: JSONDecoder, permissions: FilePermissions = .ownerReadWrite, durability: URL.ReplacementDurability = .content) {
        let url = unsafe path.withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil) }
        self.init(url: url, encoder: encoder, decoder: decoder, permissions: permissions, durability: durability)
    }

    public init(url: URL, encoder: JSONEncoder, decoder: JSONDecoder, permissions: FilePermissions = .ownerReadWrite, durability: URL.ReplacementDurability = .content) {
        self.url = url
        self.permissions = permissions
        self.durability = durability
        self.encoder = encoder
        self.decoder = decoder
    }

    // --- [OPERATIONS]

    public func load() throws(DomainError<FileReason>) -> [Entry] {
        try DomainError<FileReason>.catching(subject: url.path(percentEncoded: false)) {
            switch FilePath(url) {
            case nil: throw Errno.invalidArgument
            case .some: return try url.ifPresent { try Data(contentsOf: url) }.map { data in try decoder.decode([Entry].self, from: data) } ?? []
            }
        }
    }

    public func save(_ entries: [Entry]) throws(DomainError<FileReason>) {
        let encoded = try DomainError<FileReason>.catching(subject: url.path(percentEncoded: false)) { try encoder.encode(entries) }
        try url.writeAtomically(encoded, permissions: permissions, durability: durability)
    }

    public func remove() throws(DomainError<FileReason>) {
        _ = try DomainError<FileReason>.ifPresent(url) {
            switch FilePath(url) {
            case nil: throw Errno.invalidArgument
            case let file?: _ = try fileCall { unsafe file.withPlatformString { path in unsafe unlink(path) } }
            }
        }
    }
}
