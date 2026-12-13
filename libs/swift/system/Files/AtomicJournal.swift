internal import Darwin
internal import Encoding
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

    public func load() throws(FileError) -> [Entry] {
        switch FilePath(url) {
        case nil: throw FileError(.invalidPath(url))
        case .some: try FileError.catching { try url.ifPresent { try Data(contentsOf: url) }.map { data in try decoder.decode([Entry].self, from: data) } ?? [] }
        }
    }

    public func save(_ entries: [Entry]) throws(FileError) {
        let encoded = try FileError.catching(as: FileError.Reason.encoding) { () throws(Swift.EncodingError) in try Swift.EncodingError.converting(entries, at: []) { try encoder.encode(entries) } }
        try url.writeAtomically(encoded, permissions: permissions, durability: durability)
    }

    public func remove() throws(FileError) {
        switch FilePath(url) {
        case nil: throw FileError(.invalidPath(url))
        case let file?:
            _ = try FileError.catching(as: FileError.system(file)) { () throws(Errno) in
                try url.ifPresent { () throws(Errno) in try fileCall { unsafe file.withPlatformString { path in unsafe unlink(path) } } }
            }
        }
    }
}
