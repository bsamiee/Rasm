internal import Concurrency
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Call<Input: Sendable, Output: Sendable>: Sendable {
    public let input: Input
    private let reply: Deferred<Output, any Error>

    private init(input: Input, reply: Deferred<Output, any Error>) { (self.input, self.reply) = (input, reply) }

    deinit { reply.resolve(with: .failure(CancellationError())) }

    public func answer(_ output: Output) { reply.resolve(output) }
    public func refuse(_ failure: any Error) { reply.resolve(with: .failure(failure)) }

    public static func held() -> (calls: AsyncStream<Call>, dependency: @Sendable (Input) async throws -> Output) {
        let (calls, call) = AsyncStream<Call>.makeStream()
        let writer = Mutex<AsyncStream<Call>.Continuation?>(call)
        call.onTermination = { _ in _ = writer.withLock { $0.take() } }
        let dependency: @Sendable (Input) async throws -> Output = { input in
            try Task.checkCancellation()
            let reply = Deferred<Output, any Error>()
            switch writer.withLock(\.self)?.yield(Call(input: input, reply: reply)) {
            case .enqueued: break
            default: throw CancellationError()
            }
            return try await (reply.outcome() ?? .failure(CancellationError())).get()
        }
        return (calls, dependency)
    }
}

extension Call where Output == Void { public func answer() { answer(()) } }

extension Task where Success == Never, Failure == Never { package static func waitForCancellation() async throws(CancellationError) -> Never { try await Deferred<Never, Never>().value() } }
