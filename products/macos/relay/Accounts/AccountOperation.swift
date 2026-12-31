internal import Concurrency
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum AccountOperation: String, Sendable {
    case refresh = "Refreshing usage"
    case activate = "Switching account"
    case signIn = "Signing in"
    case remove = "Removing account"

    struct Run: Sendable {
        let account: UUID
        let token: UUID
        let kind: AccountOperation
        let task: Task<Void, Never>
    }

    struct Request<Value: Sendable>: Sendable {
        let run: Run
        let outcome: Deferred<Value, AccountError>

        func value() async throws(AccountError) -> Value {
            try await withTaskCancellationHandler { () async throws(AccountError) in
                try await outcome.value()
            } onCancel: {
                run.task.cancel()
            }
        }
    }

    fileprivate func waits(for earlier: Self) -> Bool {
        switch self {
        case .remove: true
        case .refresh: earlier == .refresh
        case .activate, .signIn: false
        }
    }
}

final class AccountOperations {
    private var runs: [UUID: AccountOperation.Run] = [:]

    func start<Value: Sendable>(_ operation: AccountOperation, on account: UUID, _ work: @escaping @MainActor (UUID) async throws(AccountError) -> Value) -> AccountOperation.Request<Value> {
        let (token, outcome) = (UUID(), Deferred<Value, AccountError>())
        let task = Task(name: operation.rawValue) {
            outcome.resolve(with: await Result { () async throws(AccountError) in try await work(token) })
            runs[token] = nil
        }
        let run = AccountOperation.Run(account: account, token: token, kind: operation, task: task)
        runs[token] = run
        return .init(run: run, outcome: outcome)
    }

    func runs(before operation: AccountOperation, on account: UUID) -> [AccountOperation.Run] { runs.values.filter { $0.account == account && operation.waits(for: $0.kind) } }

    func cancelAll() -> [AccountOperation.Run] {
        runs.values.forEach { $0.task.cancel() }
        return Array(runs.values)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [AccountOperation.Run] { func wait() async { await concurrentForEach { run in await run.task.value } } }
