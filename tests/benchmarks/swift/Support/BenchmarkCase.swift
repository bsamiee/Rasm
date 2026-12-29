internal import Benchmark

// --- [TYPES] ---------------------------------------------------------------------------

package struct BenchmarkCase<Input: Sendable, Output>: Sendable {
    package struct Reading: Sendable {
        let metric: BenchmarkMetric
        let value: @Sendable (Output) -> Int

        package init(_ name: String, _ value: @escaping @Sendable (Output) -> Int) { (metric, self.value) = (.custom(name, useScalingFactor: false), value) }
    }

    private let name: String
    private let costs: Set<Measurement>
    private let readings: [Reading]
    private let input: @Sendable () async throws(any Error) -> Input
    private let run: @Sendable (Input) async throws(any Error) -> Output
    private let check: @Sendable (Input, Output) async throws(any Error) -> Bool

    package init(
        _ operation: String, _ regime: String, _ size: Int, _ unit: String, moves costs: Set<Measurement>, timedBy readings: [Reading] = [],
        input: @escaping @Sendable (Int) async throws(any Error) -> Input, run: @escaping @Sendable (Input) async throws(any Error) -> Output,
        check: @escaping @Sendable (Input, Output) async throws(any Error) -> Bool
    ) {
        name = "\(operation)/\(regime)/\(size)-\(unit)"
        (self.costs, self.readings, self.run, self.check) = (costs, readings, run, check)
        self.input = { try await input(size) }
    }

    package func register(teardown: @escaping @Sendable (Input) async throws(any Error) -> Void = { _ in }) {
        let benchmark = Benchmark(
            name, configuration: Measurement.current.configuration(timedBy: readings.map(\.metric), moving: costs),
            closure: { (benchmark: Benchmark, input: Input) async throws(any Error) in
                let output = try await run(input)
                readings.forEach { reading in benchmark.measurement(reading.metric, reading.value(output)) }
                blackHole(output)
            }, setup: input)
        benchmark?.configuration.teardown = { [weak benchmark] in
            let fixture =
                switch benchmark?.setupState.take() as? Input {
                case let input?: input
                case nil: throw Failure.missingFixture(name)
                }
            let answer = await Result { () async throws(any Error) in
                let output = try await run(fixture)
                switch try await check(fixture, output) {
                case true: return
                case false: throw Failure.wrongAnswer(name: name, answer: String(describing: output))
                }
            }
            let closed = await withTaskCancellationShield { await Result { () async throws(any Error) in try await teardown(fixture) } }
            switch (answer, closed) {
            case (.failure(let error), .failure(let cleanup)): throw Failure.teardown(error: error, cleanup: cleanup)
            case (.failure(let error), _), (_, .failure(let error)): throw error
            case (.success, .success): return
            }
        }
    }

    private enum Failure: Error {
        case missingFixture(String)
        case wrongAnswer(name: String, answer: String)
        case teardown(error: any Error, cleanup: any Error)
    }
}
