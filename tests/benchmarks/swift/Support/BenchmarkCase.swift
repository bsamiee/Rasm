internal import Benchmark

// --- [TYPES] ---------------------------------------------------------------------------

package struct BenchmarkCase<Input: Sendable, Output: Sendable>: Sendable {
    package enum Operation: Sendable {
        case synchronous(@Sendable (Input) throws(any Error) -> Output)
        case asynchronous(@Sendable (Input) async throws(any Error) -> Output)
        case onMainActor(@MainActor @Sendable (Input) throws(any Error) -> Output)
    }

    package struct Reading: Sendable {
        let metric: BenchmarkMetric
        let value: @Sendable (Output) -> Int

        package init(_ name: String, _ value: @escaping @Sendable (Output) -> Int) { (metric, self.value) = (.custom(name, useScalingFactor: false), value) }
    }

    enum Failure: Error {
        case missingFixture(String)
        case operation(String)
        case wrongAnswer(name: String, answer: String)
        case teardown(error: any Error, cleanup: any Error)
    }

    private let name: String
    private let costs: Set<Measurement>
    private let readings: [Reading]
    private let input: @Sendable () async throws(any Error) -> Input
    private let run: Operation
    private let check: @Sendable (Input, Output) async throws(any Error) -> Bool

    package init(
        _ operation: String, _ regime: String, _ size: Int, _ unit: String, moves costs: Set<Measurement> = Set(Measurement.allCases), timedBy readings: [Reading] = [],
        input: @escaping @Sendable (Int) async throws(any Error) -> Input, run: Operation, check: @escaping @Sendable (Input, Output) async throws(any Error) -> Bool
    ) {
        name = "\(operation)/\(regime)/\(size)-\(unit)"
        (self.costs, self.readings, self.run, self.check) = (costs, readings, run, check)
        self.input = { try await input(size) }
    }

    package func register(measuring measurement: Measurement? = .current, teardown: @escaping @Sendable (Input) async throws(any Error) -> Void = { _ in }) {
        let benchmark = measurement.flatMap { measurement -> Benchmark? in
            let clocks = measurement == .timed ? readings : []
            let record: @Sendable (Output, Benchmark) -> Void =
                clocks.isEmpty
                ? { @Sendable output, _ in blackHole(output) }
                : { @Sendable output, benchmark in
                    clocks.forEach { clock in benchmark.measurement(clock.metric, clock.value(output)) }
                    blackHole(output)
                }
            let configuration = measurement.configuration(timedBy: clocks.map(\.metric), moving: costs)
            return switch run {
            case .synchronous(let run):
                Benchmark(
                    name, configuration: configuration,
                    closure: { (benchmark: Benchmark, input: Input) throws(any Error) in
                        let sample = benchmark.failureReason == nil ? record : nil
                        try sample?(run(input), benchmark)
                    }, setup: input)
            case .asynchronous(let run):
                Benchmark(
                    name, configuration: configuration,
                    closure: { (benchmark: Benchmark, input: Input) async throws(any Error) in
                        let sample = benchmark.failureReason == nil ? record : nil
                        try await sample?(run(input), benchmark)
                    }, setup: input)
            case .onMainActor(let run):
                Benchmark(
                    name, configuration: configuration,
                    closure: { @MainActor (benchmark: Benchmark, input: Input) async throws(any Error) in
                        let sample = benchmark.failureReason == nil ? record : nil
                        try sample?(run(input), benchmark)
                    }, setup: input)
            }
        }
        benchmark?.configuration.teardown = { [weak benchmark] in
            let fixture =
                switch benchmark?.setupState.take() as? Input {
                case let input?: input
                case nil: throw Failure.missingFixture(name)
                }
            let failure = benchmark?.failureReason
            let question = failure == nil ? verify : nil
            let answer = await Result { () async throws(any Error) in try await question?(fixture) }
            let closed = await withTaskCancellationShield { await Result { () async throws(any Error) in try await teardown(fixture) } }
            switch (failure, answer, closed) {
            case (let reason?, _, .failure(let cleanup)): throw Failure.teardown(error: Failure.operation(reason), cleanup: cleanup)
            case (_, .failure(let error), .failure(let cleanup)): throw Failure.teardown(error: error, cleanup: cleanup)
            case (_, .failure(let error), _), (_, _, .failure(let error)): throw error
            case (_, .success, .success): ()
            }
        }
    }

    private func verify(_ fixture: Input) async throws(any Error) {
        let output =
            switch run {
            case .synchronous(let run): try run(fixture)
            case .asynchronous(let run): try await run(fixture)
            case .onMainActor(let run): try await run(fixture)
            }
        let verdict: Result<Void, Failure> = try await check(fixture, output) ? .success(()) : .failure(.wrongAnswer(name: name, answer: String(describing: output)))
        try verdict.get()
    }
}
