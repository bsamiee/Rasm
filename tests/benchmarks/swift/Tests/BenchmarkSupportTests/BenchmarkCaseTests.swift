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

    private let events = Mutex<[Event]>([])
    private let fault: Fault?
    private let failsClose: Bool

    init(failing fault: Fault? = nil, failsClose: Bool = false) {
        self.fault = fault
        self.failsClose = failsClose
    }

    var history: [Event] { events.withLock { $0 } }

    func acquire() throws -> Self {
        events.withLock { $0.append(.acquired) }
        switch fault {
        case .acquisition:
            try close()
            throw Fault.acquisition
        default: return self
        }
    }

    func next() throws -> Int {
        let number = events.withLock { events in
            let number = events.count { event in if case .operation = event { true } else { false } } + 1
            events.append(.operation(number))
            return number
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
        events.withLock { $0.append(.closed(cancelled: Task.isCancelled)) }
        let closed: Result<Void, Fault> = failsClose ? .failure(.close) : .success(())
        try closed.get()
    }

    func register(_ body: Body, measuring measurement: BenchmarkSupport.Measurement?, moving costs: Set<BenchmarkSupport.Measurement> = [.instructions, .counted, .timed]) {
        let clock = BenchmarkCase<Fixture, Int>.Reading("count") { [self] value in
            events.withLock { $0.append(.projected(value)) }
            return value
        }
        BenchmarkCase("advance", String(describing: body), 1, "step", moves: costs, timedBy: [clock], input: { [self] _ in try acquire() }, run: body.operation) { [self] fixture, value in
            events.withLock { $0.append(.compared(value)) }
            return fixture === self && value == 3
        }.register(measuring: measurement) { fixture in try fixture.close() }
    }

    func prepared(_ body: Body, measuring measurement: BenchmarkSupport.Measurement = .timed) throws -> (Benchmark, Benchmark.BenchmarkTeardownHook) {
        let existing = Benchmark.benchmarks
        register(body, measuring: measurement)
        let registered = Benchmark.benchmarks
        try #require(registered.dropLast().elementsEqual(existing, by: { left, right in left === right }))
        let benchmark = try #require(registered.last)
        try #require(benchmark.name.elementsEqual("advance/\(body)/1-step"))
        benchmark.setupState = try acquire()
        return (benchmark, try #require(benchmark.configuration.teardown))
    }

    private func record(_ metric: BenchmarkMetric, value: Int) { events.withLock { $0.append(.delivered(metric, value)) } }

    private func measured(_ values: [Int]) -> [Event] { values.flatMap { value -> [Event] in [.operation(value), .projected(value), .delivered(.custom("count", useScalingFactor: false), value)] } }

    private func requireClosed(_ benchmark: Benchmark, after events: [Event], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let expected = events + [.closed(cancelled: false)]
        try #require(history.elementsEqual(expected), "\(benchmark.name)", sourceLocation: sourceLocation)
        let released = benchmark.setupState == nil
        try #require(released, "\(benchmark.name) retained its input", sourceLocation: sourceLocation)
    }

    func sample(_ body: Body, measuring selection: BenchmarkSupport.Measurement) async throws {
        let (benchmark, teardown) = try prepared(body, measuring: selection)
        benchmark.customMetricMeasurement = record
        await benchmark.run()
        await benchmark.run()
        let samples: [Event] = selection == .timed ? measured([1, 2]) : [.operation(1), .operation(2)]
        let observed = [Event.acquired] + samples
        try #require(history.elementsEqual(observed), "\(body)")
        try await Task {
            unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            try await teardown()
        }.value
        try requireClosed(benchmark, after: observed + [.operation(3), .compared(3)])
        try #require(benchmark.failureReason == nil, "\(body)")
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

    func failDuringTeardown() async throws {
        let (benchmark, teardown) = try prepared(.asynchronous)
        benchmark.customMetricMeasurement = record
        await benchmark.run()
        await benchmark.run()
        let samples = fault == .measured ? measured([1]) + [.operation(2)] : measured([1, 2])
        let observed = [Event.acquired] + samples
        try #require(history.elementsEqual(observed))
        let failure = try await #require(throws: BenchmarkCase<Fixture, Int>.Failure.self) { try await teardown() }
        switch failure {
        case .teardown(let error, Fault.close):
            switch (fault, error) {
            case (.measured, BenchmarkCase<Fixture, Int>.Failure.operation(let reason)):
                let reported = try #require(benchmark.failureReason)
                try #require(reason.elementsEqual(reported))
                try #require(reason.contains("measured"))
                try requireClosed(benchmark, after: observed)
            case (.mismatch, BenchmarkCase<Fixture, Int>.Failure.wrongAnswer(let name, let answer)):
                try #require(name.elementsEqual(benchmark.name))
                try #require(answer.elementsEqual("-3"))
                try requireClosed(benchmark, after: observed + [.operation(3), .compared(-3)])
            case (.answer, Fault.answer): try requireClosed(benchmark, after: observed + [.operation(3)])
            default: throw failure
            }
        default: throw failure
        }
    }

    func failDuringAcquisition() throws {
        try #require(throws: Fault.acquisition) { _ = try prepared(.synchronous) }
        let benchmark = try #require(Benchmark.benchmarks.last)
        try requireClosed(benchmark, after: [.acquired])
    }

    func refuse() throws {
        let existing = Benchmark.benchmarks
        let power = "refused: Low Power Mode is on"
        let states: [(ProcessInfo.ThermalState, Bool, [String])] = [
            (.fair, false, ["refused: thermal state 1 is above nominal"]), (.serious, false, ["refused: thermal state 2 is above nominal"]), (.nominal, true, [power]),
            (.critical, true, ["refused: thermal state 3 is above nominal", power])
        ]
        try states.forEach { thermal, lowPower, expected in
            var lines: [String] = []
            let selection = BenchmarkSupport.Measurement.select(mode: "timed", thermal: thermal, lowPower: lowPower) { lines.append($0) }
            try #require(selection == nil)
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
    @Test(arguments: ["timed", "counted", "instructions"]) func separatesSamplingFromTheAnswer(mode: String) async {
        await #expect(processExitsWith: .success) { [mode] in
            let requested = BenchmarkSupport.Measurement(rawValue: mode)
            let selection = try #require(requested)
            try await Fixture().sample(.synchronous, measuring: selection)
            try await Fixture().sample(.asynchronous, measuring: selection)
            try await Fixture().sample(.mainActor, measuring: selection)
        }
    }

    @Test(arguments: Body.allCases) private func firstWarmupFailureStopsAllLaterWork(body: Body) async {
        await #expect(processExitsWith: .success) { [body] in try await Fixture(failing: .warmup).warmUp(body) }
    }

    @Test(arguments: [Fault.measured, .answer, .mismatch]) private func preservesTheOriginalFailureWhenClosingAlsoFails(fault: Fault) async {
        await #expect(processExitsWith: .success) { [fault] in try await Fixture(failing: fault, failsClose: true).failDuringTeardown() }
    }

    @Test func partialAcquisitionReleasesItsOwnResource() async { await #expect(processExitsWith: .success) { try Fixture(failing: .acquisition).failDuringAcquisition() } }

    @Test func refusesBeforeRegisteringOrOpeningFixtures() async { await #expect(processExitsWith: .success) { try Fixture().refuse() } }
}
