internal import AsyncAlgorithms
internal import Concurrency
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class SubmissionWaits: Sendable {
    private struct State {
        var found: [AnyHashable: any Sendable] = [:]
        var waits: [@Sendable () async throws(RenderingError) -> Void] = []
    }

    @TaskLocal package static var current: SubmissionWaits?

    let showsEarlier: Bool
    private let state = Mutex(State())

    package init(showsEarlier: Bool = false) { self.showsEarlier = showsEarlier }

    package var isEmpty: Bool { state.withLock(\.waits.isEmpty) }

    func append(_ wait: @escaping @Sendable () async throws(RenderingError) -> Void) { state.withLock { held in held.waits.append(wait) } }

    package func value<Value: Sendable>(for key: some Hashable & Sendable, _ find: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        switch state.withLock({ held in held.found[AnyHashable(key)] as? Value }) {
        case let value?: return value
        case nil:
            append { [self] () async throws(RenderingError) in
                let value = try await find()
                state.withLock { held in held.found[AnyHashable(key)] = value }
            }
            throw .unmet(.requiredInput)
        }
    }

    package func collecting<Value>(_ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try Self.$current.withValue(self) { Result { () throws(RenderingError) in try body() } }.get()
    }

    package func arrive() async throws(RenderingError) {
        try await state.withLock { held in exchange(&held.waits, with: []) }.async.forEach { wait async throws(RenderingError) in try await wait() }
    }

    package static func retrying<Value>(_ body: (SubmissionWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value { try await SubmissionWaits().retrying(body) }

    private func retrying<Value>(_ body: (SubmissionWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        do throws(RenderingError) { return try await body(self) } catch where !isEmpty {
            try await arrive()
            return try await retrying(body)
        }
    }
}
