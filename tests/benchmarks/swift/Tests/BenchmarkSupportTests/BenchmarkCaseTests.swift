internal import Benchmark
internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import BenchmarkSupport

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Body: CaseIterable, Codable {
    case synchronous, asynchronous, mainActor

    var operation: BenchmarkCase<Fixture, Int>.Operation {
        switch self {
        case .synchronous: .synchronous { try $0.next() }
        case .asynchronous: .asynchronous { try $0.next() }
        case .mainActor:
            .onMainActor { fixture in
                MainActor.assertIsolated()
                return try fixture.next()
            }
        }
    }
}

private enum Fault: Error, Codable { case acquisition, warmup, reentered, measured, answer, mismatch, close }

private final class Fixture: Sendable {
    enum Event: Equatable {
        case acquired
        case operation(Int)
        case projected(Int)
        case delivered(BenchmarkMetric, Int)
        case compared(Int)
        case closed(cancelled: Bool)
    }

    private let state = Mutex((history: [Event](), calls: 0))
    private let fault: Fault?
    private let closing: Result<Void, Fault>

    init(failing fault: Fault? = nil, closing: Result<Void, Fault> = .success(())) {
        self.fault = fault
        self.closing = closing
    }

    var history: [Event] { state.withLock { $0.history } }

    func acquire() throws -> Self {
        state.withLock { $0.history.append(.acquired) }
        switch fault {
        case .acquisition:
            try close()
            throw Fault.acquisition
        default: return self
        }
    }

    func next() throws -> Int {
        let number = state.withLock { state in
            state.calls += 1
            state.history.append(.operation(state.calls))
            return state.calls
        }
        return switch (fault, number) {
        case (.warmup, 1): throw Fault.warmup
        case (.warmup, _): throw Fault.reentered
        case (.measured, 2): throw Fault.measured
        case (.answer, 3): throw Fault.answer
        case (.mismatch, 3): -3
        default: number
        }
    }

    func close() throws {
        state.withLock { $0.history.append(.closed(cancelled: Task.isCancelled)) }
        try closing.get()
    }

    private func register(_ body: Body, measuring measurement: BenchmarkSupport.Measurement?, moving costs: Set<BenchmarkSupport.Measurement> = Set(BenchmarkSupport.Measurement.allCases)) {
        let clock = BenchmarkCase<Fixture, Int>.Reading("count") { [self] value in
            state.withLock { $0.history.append(.projected(value)) }
            return value
        }
        BenchmarkCase("advance", String(describing: body), 1, "step", moves: costs, timedBy: [clock], input: { [self] _ in try acquire() }, run: body.operation) { [self] fixture, value in
            state.withLock { $0.history.append(.compared(value)) }
            return fixture === self && value == 3
        }.register(measuring: measurement) { fixture in try fixture.close() }
    }

    private func prepared(_ body: Body, measuring measurement: BenchmarkSupport.Measurement = .timed) throws -> (Benchmark, Benchmark.BenchmarkTeardownHook) {
        let existing = Benchmark.benchmarks
        register(body, measuring: measurement)
        let registered = Benchmark.benchmarks
        try #require(registered.dropLast().elementsEqual(existing, by: { left, right in left === right }))
        let benchmark = try #require(registered.last)
        try #require(benchmark.name.elementsEqual("advance/\(body)/1-step"))
        benchmark.setupState = try acquire()
        return (benchmark, try #require(benchmark.configuration.teardown))
    }

    private func requireClosed(_ benchmark: Benchmark, after events: [Event], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let expected = events + [.closed(cancelled: false)]
        try #require(history.elementsEqual(expected), "\(benchmark.name)", sourceLocation: sourceLocation)
        try #require(nil ~= benchmark.setupState, "\(benchmark.name) retained its input", sourceLocation: sourceLocation)
    }

    func sample(_ body: Body, measuring selection: BenchmarkSupport.Measurement = .timed) async throws {
        let (benchmark, teardown) = try prepared(body, measuring: selection)
        benchmark.customMetricMeasurement = { [self] metric, value in state.withLock { $0.history.append(.delivered(metric, value)) } }
        await benchmark.run()
        await benchmark.run()
        let observed =
            [Event.acquired]
            + [1, 2].flatMap { value -> [Event] in
                let delivered = selection == .timed && !(fault == .measured && value == 2)
                return delivered ? [.operation(value), .projected(value), .delivered(.custom("count", useScalingFactor: false), value)] : [.operation(value)]
            }
        try #require(history.elementsEqual(observed), "\(body)")
        switch fault {
        case nil:
            try await Task {
                unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                try await teardown()
            }.value
            try requireClosed(benchmark, after: observed + [.operation(3), .compared(3)])
            let noFailure: String? = nil
            try #require(benchmark.failureReason == noFailure, "\(body)")
        case let fault?:
            let failure = try await #require(throws: BenchmarkCase<Fixture, Int>.Failure.self) { try await teardown() }
            switch (fault, failure) {
            case (.measured, .teardown(BenchmarkCase<Fixture, Int>.Failure.operation(let reason), Fault.close)):
                let reported = try #require(benchmark.failureReason)
                try #require(reason.elementsEqual(reported))
                try #require(reason.contains("measured"))
                try requireClosed(benchmark, after: observed)
            case (.mismatch, .teardown(BenchmarkCase<Fixture, Int>.Failure.wrongAnswer(let name, let answer), Fault.close)):
                try #require(name.elementsEqual(benchmark.name))
                try #require(answer.elementsEqual("-3"))
                try requireClosed(benchmark, after: observed + [.operation(3), .compared(-3)])
            case (.answer, .teardown(Fault.answer, Fault.close)): try requireClosed(benchmark, after: observed + [.operation(3)])
            default: throw failure
            }
        }
    }

    func warmUp(_ body: Body) async throws {
        let (benchmark, teardown) = try prepared(body)
        await benchmark.run()
        let first = try #require(benchmark.failureReason)
        try #require(first.contains("warmup"))
        await benchmark.run()
        await benchmark.run()
        try await teardown()
        let reported = try #require(benchmark.failureReason)
        try #require(reported.elementsEqual(first))
        try requireClosed(benchmark, after: [.acquired, .operation(1)])
    }

    func failDuringAcquisition() throws {
        try #require(throws: Fault.acquisition) { _ = try prepared(.synchronous) }
        let benchmark = try #require(Benchmark.benchmarks.last)
        try requireClosed(benchmark, after: [.acquired])
    }

    func refuse() throws {
        let existing = Benchmark.benchmarks
        let noSelection: BenchmarkSupport.Measurement? = nil
        let power = "refused: Low Power Mode is on"
        let states: [(ProcessInfo.ThermalState, Bool, [String])] = [
            (.fair, false, ["refused: thermal state 1 is above nominal"]), (.serious, false, ["refused: thermal state 2 is above nominal"]), (.nominal, true, [power]),
            (.critical, true, ["refused: thermal state 3 is above nominal", power])
        ]
        try states.forEach { thermal, lowPower, expected in
            var lines: [String] = []
            let selection = BenchmarkSupport.Measurement.select(mode: "timed", thermal: thermal, lowPower: lowPower) { lines.append($0) }
            try #require(selection == noSelection)
            register(.synchronous, measuring: selection)
            register(.asynchronous, measuring: selection)
            try #require(lines.elementsEqual(expected))
            try #require(Benchmark.benchmarks.elementsEqual(existing, by: { left, right in left === right }))
        }
        register(.synchronous, measuring: .timed, moving: [.instructions])
        register(.asynchronous, measuring: .timed, moving: [.counted])
        try #require(Benchmark.benchmarks.elementsEqual(existing, by: { left, right in left === right }))
        try #require(history.isEmpty)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct BenchmarkCaseTests {
    @Test(arguments: BenchmarkSupport.Measurement.allCases) func separatesSamplingFromTheAnswer(mode: BenchmarkSupport.Measurement) async {
        await #expect(processExitsWith: .success) { [mode] in
            try await Fixture().sample(.synchronous, measuring: mode)
            try await Fixture().sample(.asynchronous, measuring: mode)
            try await Fixture().sample(.mainActor, measuring: mode)
        }
    }

    @Test(arguments: Body.allCases) private func firstWarmupFailureStopsAllLaterWork(body: Body) async {
        await #expect(processExitsWith: .success) { [body] in try await Fixture(failing: .warmup).warmUp(body) }
    }

    @Test(arguments: [Fault.measured, .answer, .mismatch]) private func preservesTheOriginalFailureWhenClosingAlsoFails(fault: Fault) async {
        await #expect(processExitsWith: .success) { [fault] in try await Fixture(failing: fault, closing: .failure(.close)).sample(.asynchronous) }
    }

    @Test func partialAcquisitionReleasesItsOwnResource() async { await #expect(processExitsWith: .success) { try Fixture(failing: .acquisition).failDuringAcquisition() } }

    @Test func refusesBeforeRegisteringOrOpeningFixtures() async { await #expect(processExitsWith: .success) { try Fixture().refuse() } }
}
