internal import Dispatch
public import Foundation
internal import System
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct MachineLock: Sendable {
    private struct Holder: Codable {
        let name: String
        let process: Int32
        let owner: Int32
        let epoch: String
    }

    private let file: URL
    private let epoch: String
    private let line = DispatchQueue(label: "MachineLock")

    public init(_ file: URL, epoch: String = "") { (self.file, self.epoch) = (file, epoch) }

    private var holder: Holder? {
        let mark = FileManager.default.contents(atPath: file.path(percentEncoded: false)) ?? Data()
        return switch (mark.isEmpty, Result { try JSONDecoder().decode(Holder.self, from: mark) }) {
        case (true, _): nil
        case (false, .success(let holder)): holder
        case (false, .failure): Holder(name: "An unknown process", process: 0, owner: 0, epoch: epoch)
        }
    }

    @discardableResult public func withLock<Value>(recover: (_ holder: String) async throws -> Void = { _ in }, _ body: () async throws -> Value) async throws -> Value {
        switch holder?.owner == getppid() {
        case true: return try await marking(recover, body)
        case false:
            let turn = try await withCheckedThrowingContinuation { (turn: CheckedContinuation<FileDescriptor, any Error>) in
                line.async {
                    let path = FilePath(file.path(percentEncoded: false))
                    turn.resume(with: Result { try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveLock, .closeOnExec], permissions: .ownerReadWrite) })
                }
            }
            defer { do { try turn.close() } catch { preconditionFailure("\(file) stays locked: \(error)") } }
            return try await marking(recover, body)
        }
    }

    private func marking<Value>(_ recover: (_ holder: String) async throws -> Void, _ body: () async throws -> Value) async throws -> Value {
        let before = holder
        let lender = before.flatMap { before in before.owner == getppid() ? Holder(name: before.name, process: before.owner, owner: before.owner, epoch: epoch) : nil }
        let own = Holder(name: Test.current?.name ?? "A child process", process: getpid(), owner: lender?.process ?? getpid(), epoch: epoch)
        switch before {
        case let dead? where dead.epoch == epoch && dead.process != getppid(): try await recover("\(dead.name) in process \(dead.process)")
        case .some, nil: ()
        }
        try JSONEncoder().encode(own).write(to: file)
        let result = await Result { try await body() }
        switch holder?.process == own.process {
        case true: try (lender.map { lender in try JSONEncoder().encode(lender) } ?? Data()).write(to: file)
        case false: ()
        }
        return try result.get()
    }
}
