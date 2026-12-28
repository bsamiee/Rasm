public import Benchmark

// --- [TYPES] ---------------------------------------------------------------------------

public struct BenchmarkCase<Input: Sendable, Output>: Sendable {
    public struct Reading: Sendable {
        let metric: BenchmarkMetric
        let value: @Sendable (Output) -> Int

        public init(_ name: String, _ value: @escaping @Sendable (Output) -> Int) { (metric, self.value) = (.custom(name, useScalingFactor: false), value) }
    }

    private let name: String
    private let costs: Set<Measurement>
    private let readings: [Reading]
    private let input: @Sendable () async throws(any Error) -> Input
    private let run: @Sendable (Input) async throws(any Error) -> Output
    private let check: @Sendable (Input, Output) async throws(any Error) -> Bool

    public init(
        _ operation: String, _ regime: String, _ size: Int, _ unit: String, moves costs: Set<Measurement>, timedBy readings: [Reading] = [],
        input: @escaping @Sendable (Int) async throws(any Error) -> Input, run: @escaping @Sendable (Input) async throws(any Error) -> Output,
        check: @escaping @Sendable (Input, Output) async throws(any Error) -> Bool
    ) {
        name = "\(operation)/\(regime)/\(size)-\(unit)"
        (self.costs, self.readings, self.run, self.check) = (costs, readings, run, check)
        self.input = { try await input(size) }
    }

    public func register(teardown: @escaping @Sendable (Input) async throws(any Error) -> Void = { _ in }) {
        let benchmark = Benchmark(
            name, configuration: Measurement.current.configuration(timedBy: readings.map(\.metric), moving: costs),
            closure: { (benchmark: Benchmark, input: Input) async throws(any Error) in
                let output = try await run(input)
                readings.forEach { reading in benchmark.measurement(reading.metric, reading.value(output)) }
                blackHole(output)
            }, setup: input)
        benchmark?.configuration.teardown = { [weak benchmark] in
            switch benchmark?.setupState.take() as? Input {
            case let input?: try await verify(input, teardown: teardown)
            case nil: throw WrongAnswer(name: name, answer: "Missing benchmark fixture")
            }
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

private struct WrongAnswer: Error {
    let name: String
    let answer: String
}
