public import Benchmark

// --- [TYPES] ---------------------------------------------------------------------------

public struct BenchmarkCase<Input: Sendable, Output>: Sendable {
    private let name: String
    private let costs: Set<Measurement>
    private let input: @Sendable () async throws(any Error) -> Input
    private let run: @Sendable (Input) async throws(any Error) -> Output
    private let check: @Sendable (Input, Output) async throws(any Error) -> Bool

    public init(
        _ operation: String, _ regime: String, _ size: Int, _ unit: String, moves costs: Set<Measurement>, input: @escaping @Sendable (Int) async throws(any Error) -> Input,
        run: @escaping @Sendable (Input) async throws(any Error) -> Output, check: @escaping @Sendable (Input, Output) async throws(any Error) -> Bool
    ) {
        name = "\(operation)/\(regime)/\(size)-\(unit)"
        (self.costs, self.run, self.check) = (costs, run, check)
        self.input = { try await input(size) }
    }

    public func register(teardown: @escaping @Sendable (Input) async throws(any Error) -> Void = { _ in }) {
        let measurement = Measurement.current
        var configuration = measurement.configuration()
        configuration.skip = configuration.skip || !costs.contains(measurement)
        configuration.warmupIterations = 3
        configuration.maxDuration = measurement == .timed ? .seconds(1) : .milliseconds(100)
        Benchmark(name, configuration: configuration, closure: { _, value in blackHole(try await run(value)) }, setup: input)?.releaseFixture(Input.self) { _, value in
            try await verify(value, teardown: teardown)
        }
    }

    private func verify(_ input: Input, teardown: @Sendable (Input) async throws(any Error) -> Void) async throws(any Error) {
        let answer = await Result { () async throws(any Error) in
            let output = try await run(input)
            switch try await check(input, output) {
            case true: return
            case false: throw WrongAnswer(name: name, answer: String(describing: output))
            }
        }
        let closed = await withTaskCancellationShield { await Result { () async throws(any Error) in try await teardown(input) } }
        switch (answer, closed) {
        case (.failure(let error), .failure(let cleanup)): throw TeardownFailure(error: error, cleanup: cleanup)
        case (.failure(let error), _), (_, .failure(let error)): throw error
        case (.success, .success): return
        }
    }
}

private struct TeardownFailure: Error {
    let error: any Error
    let cleanup: any Error
}

public struct WrongAnswer: Error {
    public let name: String
    public let answer: String
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Benchmark {
    public func releaseFixture<Input: Sendable>(_: Input.Type, after finish: @escaping @Sendable (Benchmark, Input) async throws(any Error) -> Void = { _, _ in }) {
        configuration.teardown = { [weak self, next = configuration.teardown, name] in
            switch (self, self?.setupState.take() as? Input) {
            case (let benchmark?, let input?): try await finish(benchmark, input)
            default: throw WrongAnswer(name: name, answer: "Missing benchmark fixture")
            }
            try await next?()
        }
    }
}
