public import Benchmark

// --- [TYPES] ---------------------------------------------------------------------------

public enum Regime: String, CaseIterable, Sendable {
    case easy
    case hard
}

public enum BenchmarkProfile: Sendable {
    case cpu
    case alloc
    case async
    case gpu

    public var metrics: [BenchmarkMetric] {
        switch self {
        case .cpu: BenchmarkMetric.default + BenchmarkMetric.arc
        case .alloc: BenchmarkMetric.default + BenchmarkMetric.arc + [.mallocCountSmall, .mallocCountLarge]
        case .async: [.wallClock, .cpuTotal, .throughput, .mallocCountTotal, .mallocBytesCount, .instructions] + BenchmarkMetric.arc
        case .gpu: [.wallClock, .cpuTotal, .mallocCountTotal, GPUMetric.frameTimeMicroseconds, GPUMetric.counterTimeMicroseconds]
        }
    }

    public var budgets: [BenchmarkMetric: Int] {
        switch self {
        case .cpu, .alloc, .async: [:]
        case .gpu: [GPUMetric.frameTimeMicroseconds: Int(GPUMetric.frameBudget / .microseconds(1))]
        }
    }

    public func configuration(tags: [String: String], warmupIterations: Int = 3, maxIterations: Int = 1_000) -> Benchmark.Configuration {
        Benchmark.Configuration(metrics: metrics, tags: tags, warmupIterations: warmupIterations, maxIterations: maxIterations)
    }
}

public enum GPUMetric: Sendable {
    public static let frameTimeMicroseconds: BenchmarkMetric = .custom("gpuFrameTimeMicroseconds", polarity: .prefersSmaller, useScalingFactor: false)
    public static let counterTimeMicroseconds: BenchmarkMetric = .custom("gpuCounterTimeMicroseconds", polarity: .prefersSmaller, useScalingFactor: false)
    public static let frameBudget: Duration = .milliseconds(2)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct BenchmarkAxis<Variant: Sendable>: Sendable {
    public let tag: String
    public let prefix: String
    public let variants: [Variant]

    public init(tag: String, variants: [Variant], prefix: String = "") {
        self.tag = tag
        self.prefix = prefix
        self.variants = variants
    }
}

extension BenchmarkAxis where Variant == Regime { public static var regimes: Self { Self(tag: "regime", variants: Regime.allCases) } }

extension BenchmarkAxis where Variant == Int {
    public static var linear: Self { sizes([16, 64, 256, 1_024, 4_096]) }
    public static var quadratic: Self { sizes([8, 16, 32, 64]) }

    public static func sizes(_ sizes: [Int]) -> Self { Self(tag: "size", variants: sizes, prefix: "n=") }
}

public struct DeterministicPRNG: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64 = 0x5241_534D_2026_0604) { self.state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func register<Variant: Sendable, Input: Sendable>(
    _ baseName: String, over axis: BenchmarkAxis<Variant>, profile: BenchmarkProfile, maxIterations: Int,
    build: @escaping @Sendable (Variant) async throws -> Input, measure: @escaping @Sendable (Input, (BenchmarkMetric, Int) -> Void) async throws -> Int
) {
    axis.variants.forEach { variant in
        let name = "\(baseName)/\(axis.prefix)\(variant)"
        let budgets = profile.budgets
        let configuration = profile.configuration(tags: [axis.tag: "\(variant)"], maxIterations: maxIterations)
        Benchmark(name, configuration: configuration) { (benchmark: Benchmark, fixture: (input: Input, digest: Int)) async throws in
            benchmark.startMeasurement()
            let digest = try await measure(fixture.input) { metric, value in
                benchmark.measurement(metric, value)
                switch budgets[metric] {
                case let budget? where value > budget: benchmark.error("\(name) measured \(metric) at \(value), over its budget of \(budget)")
                default: break
                }
            }
            blackHole(digest)
            benchmark.stopMeasurement()
            precondition(digest == fixture.digest, "Correctness digest mismatch for \(name): expected \(fixture.digest), got \(digest)")
        } setup: {
            let input = try await build(variant)
            return (input: input, digest: try await measure(input) { _, _ in })
        }
    }
}
