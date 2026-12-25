internal import Dispatch
public import Foundation
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct MachineLock: Sendable {
    private let file: URL
    private let line = DispatchQueue(label: "MachineLock")

    public init(_ file: URL) { self.file = file }

    @discardableResult public func withLock<Value>(recover: () async throws -> Void = {}, _ body: () async throws -> Value) async throws -> Value {
        let held = try await withCheckedThrowingContinuation { (turn: CheckedContinuation<FileDescriptor, any Error>) in
            line.async {
                turn.resume(
                    with: Result { try FileDescriptor.open(FilePath(file.path(percentEncoded: false)), .readWrite, options: [.create, .exclusiveLock, .closeOnExec], permissions: .ownerReadWrite) })
            }
        }
        defer { do { try held.close() } catch { preconditionFailure("\(file) stays locked: \(error)") } }
        return try await withParentLock(recover: recover, body)
    }

    @discardableResult public func withParentLock<Value>(recover: () async throws -> Void = {}, _ body: () async throws -> Value) async throws -> Value {
        let mark = Data(String(UInt64.random(in: .min ... .max)).utf8)
        switch try Data(contentsOf: file).isEmpty {
        case true: ()
        case false: try await recover()
        }
        try mark.write(to: file)
        let value = try await body()
        switch try Data(contentsOf: file) == mark {
        case true: try Data().write(to: file)
        case false: ()
        }
        return value
    }
}
