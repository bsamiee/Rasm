public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct JSONFile<Value: Codable & Sendable>: Sendable {
    @Init(label: "_") public let url: URL
    @Init(.public, default: JSONEncoder()) private let encoder: JSONEncoder
    @Init(.public, default: JSONDecoder()) private let decoder: JSONDecoder
    @Init(default: FilePermissions.ownerReadWrite) public let permissions: FilePermissions
    @Init(default: URL.Durability.ordered) public let durability: URL.Durability

    public func read(maximumBytes: Int? = nil) throws(FileError) -> Value? {
        try url.contents(maximumBytes: maximumBytes).map { data throws(FileError) in try FileError.catching(at: url.localPath) { try decoder.decode(Value.self, from: data) } }
    }

    public func readWithRevision(
        reusing previous: (value: Value, revision: Stat.Revision)? = nil, maximumBytes: Int? = nil, attempts: Int = 2
    ) throws(FileError) -> (value: Value, revision: Stat.Revision)? {
        try url.readRegularFile(reusing: previous, maximumBytes: maximumBytes, attempts: attempts) { data in try decoder.decode(Value.self, from: data) }
    }

    private func encoded(_ value: Value) throws(FileError) -> Data { try FileError.catching(at: url.localPath) { try encoder.encode(value) } }

    public func write(_ value: Value, replacing: Bool = true) throws(FileError) { try url.writeAtomically(encoded(value), permissions: permissions, durability: durability, replacing: replacing) }

    public func write(_ value: Value, replacing revision: Stat.Revision?) throws(FileError) -> Stat.Revision {
        try url.writeAtomically(encoded(value), permissions: permissions, durability: durability, replacing: revision != nil, matching: revision, synchronize: nil)
    }

    @discardableResult public func remove() throws(FileError) -> Bool { try url.remove() }
}
