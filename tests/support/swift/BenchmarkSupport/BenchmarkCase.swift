internal import Benchmark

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

    public func register() {
        [Measurement.current].filter(costs.contains).forEach { measurement in
            var configuration = measurement.configuration()
            configuration.warmupIterations = 3
            configuration.maxDuration = measurement == .timed ? .seconds(1) : .milliseconds(100)
            Benchmark(name, configuration: configuration) { (_: Benchmark, input: Input) async throws(any Error) in
                blackHole(try await run(input))
            } setup: {
                try await input()
            } teardown: {
                let input = try await input()
                let output = try await run(input)
                switch try await check(input, output) {
                case true: ()
                case false: throw WrongAnswer(name: name, answer: String(describing: output))
                }
            }
        }
    }
}

public struct WrongAnswer: Error {
    public let name: String
    public let answer: String
}
