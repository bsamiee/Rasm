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

    public func read() throws(FileError) -> Value? { try url.contents().map { data throws(FileError) in try FileError.catching(at: url.localPath) { try decoder.decode(Value.self, from: data) } } }

    public func write(_ value: Value) throws(FileError) {
        try url.writeAtomically(FileError.catching(at: url.localPath) { try encoder.encode(value) }, permissions: permissions, durability: durability)
    }

    @discardableResult public func remove() throws(FileError) -> Bool { try url.remove() }
}
