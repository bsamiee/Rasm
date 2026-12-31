internal import Files
public import Foundation
internal import System
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct MachineLock: Sendable {
    private struct Holder: Codable {
        let name: String
        let process: Int32
    }

    private struct Mark: Codable {
        let epoch: String
        let owner: Holder
        let borrower: Holder?

        func lending(to borrower: Holder?) -> Self { Self(epoch: epoch, owner: owner, borrower: borrower) }
    }

    private let file: URL
    private let epoch: String

    public init(_ file: URL, epoch: String = "") { (self.file, self.epoch) = (file, epoch) }

    private var mark: Mark? {
        get throws {
            switch try file.contents() {
            case let data? where !data.isEmpty:
                do {
                    let mark = try JSONDecoder().decode(Mark.self, from: data)
                    return mark.epoch == epoch ? mark : nil
                } catch { return Mark(epoch: epoch, owner: Holder(name: "An unknown process", process: 0), borrower: nil) }
            default: return nil
            }
        }
    }

    private var lender: Mark? { get throws { try mark.flatMap { $0.owner.process == getppid() ? $0 : nil } } }
    private var loan: URL { file.appendingPathExtension("loan") }

    @discardableResult public func withLock<Value>(recover: (_ holder: String) async throws -> Void = { _ in }, _ body: () async throws -> Value) async throws -> Value {
        let current = Holder(name: Test.current?.name ?? "A child process", process: getpid())
        func begin(_ mark: Mark, after previous: Holder?) async throws {
            switch previous {
            case let dead?: try await recover("\(dead.name) in process \(dead.process)")
            case nil: ()
            }
            try Task.checkCancellation()
            try save(mark)
        }
        let borrowed: Value? =
            switch try lender {
            case .some:
                try await locked(loan) { () async throws -> Value? in
                    switch try lender {
                    case let parent?:
                        try await begin(parent.lending(to: current), after: parent.borrower)
                        return try await Result(catching: body).get { try save(parent.lending(to: nil)) }
                    case nil: return nil
                    }
                }
            case nil: nil
            }
        return switch borrowed {
        case let value?: value
        case nil:
            try await locked(file.appendingPathExtension("owner")) {
                try await locked(loan) {
                    let previous = try mark
                    try await begin(Mark(epoch: epoch, owner: current, borrower: nil), after: previous?.borrower ?? previous?.owner)
                }
                return try await Result(catching: body).get {
                    try await locked(loan) {
                        switch try mark {
                        case let active? where active.owner.process == current.process && active.borrower == nil: try save(nil)
                        default: ()
                        }
                    }
                }
            }
        }
    }

    func recoverBorrower(_ recover: () async throws -> Void) async throws {
        try await locked(loan) {
            let parent = try #require(try mark)
            try #require(parent.owner.process == getpid())
            try #require(parent.borrower != nil)
            try await recover()
            try save(parent.lending(to: nil))
        }
    }

    private func locked<Value>(_ url: URL, _ body: () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let descriptor = try FileDescriptor.open(url.localPath, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)
        return try await Result {
            do { try await descriptor.lock(.exclusive) } catch where Task.isCancelled { throw CancellationError() }
            try Task.checkCancellation()
            return try await body()
        }.get { try descriptor.close() }
    }

    private func save(_ mark: Mark?) throws { try (mark.map { try JSONEncoder().encode($0) } ?? Data()).write(to: file, options: .atomic) }
}
