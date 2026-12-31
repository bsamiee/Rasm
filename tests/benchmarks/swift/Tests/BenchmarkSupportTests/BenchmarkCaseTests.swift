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

    func prepared(_ body: Body, measuring measurement: BenchmarkSupport.Measurement = .timed) throws -> Benchmark {
        let existing = Benchmark.benchmarks
        register(body, measuring: measurement)
        let registered = Benchmark.benchmarks
        try #require(registered.count == existing.count + 1)
        try #require(registered.dropLast().elementsEqual(existing, by: { left, right in left === right }))
        let benchmark = try #require(registered.last)
        try #require(benchmark.name == "advance/\(body)/1-step")
        benchmark.setupState = try acquire()
        return benchmark
    }

    func record(_ metric: BenchmarkMetric, value: Int) { events.withLock { $0.append(.delivered(metric, value)) } }
}

private func measured(_ values: [Int]) -> [Fixture.Event] {
    values.flatMap { value -> [Fixture.Event] in [.operation(value), .projected(value), .delivered(.custom("count", useScalingFactor: false), value)] }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct BenchmarkCaseTests {
    @Test(arguments: Body.allCases, ["timed", "counted", "instructions"]) private func separatesSamplingFromTheAnswer(body: Body, mode: String) async {
        await #expect(processExitsWith: .success) { [body, mode] in
            let fixture = Fixture()
            let selection = try #require(BenchmarkSupport.Measurement(rawValue: mode))
            let benchmark = try fixture.prepared(body, measuring: selection)
            let teardown = try #require(benchmark.configuration.teardown)
            benchmark.customMetricMeasurement = fixture.record
            await benchmark.run()
            await benchmark.run()
            let samples: [Fixture.Event] = mode == "timed" ? measured([1, 2]) : [.operation(1), .operation(2)]
            try #require(fixture.history == [.acquired] + samples)
            let start = AsyncStream<Void>.makeStream()
            let cancelled = Task {
                _ = await start.stream.first { _ in true }
                try #require(Task.isCancelled)
                try await teardown()
            }
            cancelled.cancel()
            start.continuation.finish()
            try await cancelled.value
            try #require(fixture.history == [.acquired] + samples + [.operation(3), .compared(3), .closed(cancelled: false)])
            try #require(benchmark.setupState == nil)
            try #require(benchmark.failureReason == nil)
        }
    }

    @Test(arguments: Body.allCases) private func firstWarmupFailureStopsAllLaterWork(body: Body) async {
        await #expect(processExitsWith: .success) { [body] in
            let fixture = Fixture(failing: .warmup)
            let benchmark = try fixture.prepared(body)
            let teardown = try #require(benchmark.configuration.teardown)
            await benchmark.run()
            let first = try #require(benchmark.failureReason)
            try #require(first.contains("warmup"))
            await benchmark.run()
            await benchmark.run()
            try await teardown()
            try #require(benchmark.failureReason == first)
            try #require(benchmark.setupState == nil)
            try #require(fixture.history == [.acquired, .operation(1), .closed(cancelled: false)])
        }
    }

    @Test(arguments: [Fault.measured, .answer, .mismatch]) private func preservesTheOriginalFailureWhenClosingAlsoFails(fault: Fault) async {
        await #expect(processExitsWith: .success) { [fault] in
            let fixture = Fixture(failing: fault, failsClose: true)
            let benchmark = try fixture.prepared(.asynchronous)
            let teardown = try #require(benchmark.configuration.teardown)
            benchmark.customMetricMeasurement = fixture.record
            await benchmark.run()
            await benchmark.run()
            let samples: [Fixture.Event] = fault == .measured ? measured([1]) + [.operation(2)] : measured([1, 2])
            try #require(fixture.history == [.acquired] + samples)
            let error = try await #require(throws: (any Error).self) { try await teardown() }
            let reasons = String(reflecting: error)
            let original = fault == .mismatch ? "wrongAnswer" : String(describing: fault)
            try #require(reasons.contains(original))
            try #require(reasons.contains("close"))
            let answer: [Fixture.Event] =
                switch fault {
                case .measured: []
                case .mismatch: [.operation(3), .compared(-3)]
                default: [.operation(3)]
                }
            try #require(fixture.history == [.acquired] + samples + answer + [.closed(cancelled: false)])
            try #require(benchmark.setupState == nil)
        }
    }

    @Test func partialAcquisitionReleasesItsOwnResource() async {
        await #expect(processExitsWith: .success) {
            let fixture = Fixture(failing: .acquisition)
            try #require(throws: Fault.acquisition) { _ = try fixture.prepared(.synchronous) }
            try #require(fixture.history == [.acquired, .closed(cancelled: false)])
            let benchmark = try #require(Benchmark.benchmarks.last)
            try #require(benchmark.setupState == nil)
        }
    }

    @Test(arguments: [(1, false), (2, false), (0, true), (3, true), (0, false)]) func refusesBeforeRegisteringOrOpeningFixtures(state: Int, lowPower: Bool) async {
        await #expect(processExitsWith: .success) { [state, lowPower] in
            let existing = Benchmark.benchmarks
            let fixture = Fixture()
            let thermal = try #require(ProcessInfo.ThermalState(rawValue: state))
            var lines: [String] = []
            let selection = BenchmarkSupport.Measurement.select(mode: "timed", thermal: thermal, lowPower: lowPower) { lines.append($0) }
            fixture.register(.synchronous, measuring: selection, moving: [.instructions])
            fixture.register(.asynchronous, measuring: selection, moving: [.counted])
            let expected = (state == 0 ? [] : ["refused: thermal state \(state) is above nominal"]) + (lowPower ? ["refused: Low Power Mode is on"] : [])
            try #require(lines == expected)
            try #require(selection == (expected.isEmpty ? .timed : nil))
            try #require(Benchmark.benchmarks.elementsEqual(existing, by: { left, right in left === right }))
            try #require(fixture.history.isEmpty)
        }
    }
}
