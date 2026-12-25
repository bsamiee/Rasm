public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct AtomicJournal<Entry: Codable & Sendable>: Sendable {
    public let path: FilePath
    @Init(.public, default: JSONEncoder()) private let encoder: JSONEncoder
    @Init(.public, default: JSONDecoder()) private let decoder: JSONDecoder
    @Init(default: FilePermissions.ownerReadWrite) public let permissions: FilePermissions
    @Init(default: URL.Durability.content) public let durability: URL.Durability

    public func load() throws(FileError) -> [Entry] { try FileError.ifPresent(path.url) { try decoder.decode([Entry].self, from: Data(contentsOf: path.url)) } ?? [] }

    public func save(_ entries: [Entry]) throws(FileError) {
        try path.url.writeAtomically(FileError.catching(at: path) { try encoder.encode(entries) }, permissions: permissions, durability: durability)
    }

    public func remove() throws(FileError) { _ = try FileError.ifPresent(path.url) { try path.unlink() } }
}
