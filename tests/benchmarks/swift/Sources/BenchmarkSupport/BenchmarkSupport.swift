public import Benchmark
public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum Regime: String, CaseIterable, Sendable {
    case easy
    case hard

    public var label: String { rawValue }
}

public enum BenchmarkProfile: Sendable {
    case cpu
    case alloc
    case async
    case gpu

    public var metrics: [BenchmarkMetric] {
        switch self {
            case .cpu:
                BenchmarkMetric.default + BenchmarkMetric.arc
            case .alloc:
                BenchmarkMetric.default + BenchmarkMetric.arc + [.mallocCountSmall, .mallocCountLarge]
            case .async:
                [.wallClock, .cpuTotal, .throughput, .mallocCountTotal, .mallocBytesCount, .instructions] + BenchmarkMetric.arc
            case .gpu:
                [.wallClock, .cpuTotal, .mallocCountTotal, GPUMetric.frameTimeMicroseconds, GPUMetric.counterTimeMicroseconds]
        }
    }

    public func configuration(
        tags: [String: String] = [:],
        scalingFactor: BenchmarkScalingFactor = .one,
        warmupIterations: Int = 3,
        maxDuration: Duration = .seconds(1),
        maxIterations: Int = 1_000,
        extraMetrics: [BenchmarkMetric] = [],
    ) -> Benchmark.Configuration {
        Benchmark.Configuration(
            metrics: metrics + extraMetrics,
            tags: tags,
            warmupIterations: warmupIterations,
            scalingFactor: scalingFactor,
            maxDuration: maxDuration,
            maxIterations: maxIterations,
        )
    }
}

public enum GPUMetric: Sendable {
    public static let frameTimeMicroseconds: BenchmarkMetric = .custom("gpuFrameTimeMicroseconds", polarity: .prefersSmaller, useScalingFactor: false)
    public static let counterTimeMicroseconds: BenchmarkMetric = .custom("gpuCounterTimeMicroseconds", polarity: .prefersSmaller, useScalingFactor: false)
    public static let frameBudgetMilliseconds: Double = 2.0
}

public enum ScalingSchedule: Sendable {
    public static let linear: [Int] = [16, 64, 256, 1_024, 4_096]
    public static let quadratic: [Int] = [8, 16, 32, 64]
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DeterministicPRNG: Sendable {
    // --- [STATE]

    private var state: UInt64

    public init(seed: UInt64 = 0x5241_534D_2026_0604) {
        self.state = seed
    }

    // --- [GENERATION]

    public mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    public mutating func nextUnitDouble() -> Double {
        Double(nextUInt64() >> 11) * (1.0 / Double(UInt64(1) << 53))
    }

    public mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + nextUnitDouble() * (range.upperBound - range.lowerBound)
    }

    public mutating func nextFloat(in range: ClosedRange<Float>) -> Float {
        Float(nextDouble(in: Double(range.lowerBound)...Double(range.upperBound)))
    }

    public mutating func nextInt(in range: Range<Int>) -> Int {
        guard !range.isEmpty else { return range.lowerBound }
        return range.lowerBound + Int(nextUInt64() % UInt64(range.count))
    }

    public mutating func nextBytes(count: Int) -> [UInt8] {
        (0..<max(0, count)).map { _ in UInt8(truncatingIfNeeded: nextUInt64()) }
    }
}

public struct Digest: Equatable, Hashable, Sendable {
    // --- [CONSTANTS]

    public static let offsetBasis: UInt64 = 0xCBF2_9CE4_8422_2325
    private static let prime: UInt64 = 0x0000_0100_0000_01B3

    // --- [STATE]

    public private(set) var rawValue: UInt64

    public init(rawValue: UInt64 = Self.offsetBasis) {
        self.rawValue = rawValue
    }

    // --- [MIXING]

    public mutating func combine(_ value: UInt64) {
        rawValue = (rawValue ^ value) &* Self.prime
    }

    public mutating func combine(_ value: Int) {
        combine(UInt64(bitPattern: Int64(value)))
    }

    public mutating func combine(_ value: Bool) {
        combine(value ? UInt64(1) : UInt64(0))
    }

    public mutating func combine(_ value: Double) {
        let normalized = value == 0 ? 0.0 : value
        combine(normalized.bitPattern)
    }

    public mutating func combine(_ value: Float) {
        let normalized = value == 0 ? Float(0) : value
        combine(UInt64(normalized.bitPattern))
    }

    public mutating func combine(_ value: CGFloat) {
        combine(Double(value))
    }

    public mutating func combine(_ point: CGPoint) {
        combine(point.x)
        combine(point.y)
    }

    public mutating func combine(_ rect: CGRect) {
        combine(rect.origin.x)
        combine(rect.origin.y)
        combine(rect.size.width)
        combine(rect.size.height)
    }

    public mutating func combine(_ vector: SIMD3<Double>) {
        combine(vector.x)
        combine(vector.y)
        combine(vector.z)
    }

    public mutating func combine(_ vector: SIMD4<Float>) {
        combine(vector.x)
        combine(vector.y)
        combine(vector.z)
        combine(vector.w)
    }

    public mutating func combine(_ text: some StringProtocol) {
        combine(text.utf8.count)
        for byte in text.utf8 {
            combine(UInt64(byte))
        }
    }

    public mutating func combine(bytes: some Sequence<UInt8>) {
        for byte in bytes {
            combine(UInt64(byte))
        }
    }

    public static func compute<E: Error>(_ build: (inout Self) throws(E) -> Void) throws(E) -> Self {
        var digest = Self()
        try build(&digest)
        return digest
    }
}

public struct VerifiedFixture<Input: Sendable>: Sendable {
    public let input: Input
    public let expectedDigest: Digest

    public init(input: Input, expectedDigest: Digest) {
        self.input = input
        self.expectedDigest = expectedDigest
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func verifyDigest(_ actual: Digest, expected: Digest, label: String) {
    precondition(actual == expected, "Correctness digest mismatch for \(label): expected \(expected.rawValue), got \(actual.rawValue)")
}

public func verifyCondition(_ condition: Bool, label: String) {
    precondition(condition, "Benchmark invariant failed: \(label)")
}

public func registerRegimes<Input: Sendable>(
    _ baseName: String,
    profile: BenchmarkProfile = .cpu,
    scalingFactor: BenchmarkScalingFactor = .one,
    maxIterations: Int = 1_000,
    build: @escaping @Sendable (Regime) throws -> Input,
    measure: @escaping @Sendable (Input) throws -> Digest,
) {
    for regime in Regime.allCases {
        let name = "\(baseName)/\(regime.label)"
        let configuration = profile.configuration(
            tags: ["regime": regime.label],
            scalingFactor: scalingFactor,
            maxIterations: maxIterations,
        )
        Benchmark(name, configuration: configuration) { (benchmark: Benchmark, fixture: VerifiedFixture<Input>) throws in
            benchmark.startMeasurement()
            let digest = try measure(fixture.input)
            blackHole(digest)
            benchmark.stopMeasurement()
            verifyDigest(digest, expected: fixture.expectedDigest, label: name)
        } setup: {
            let input = try build(regime)
            let expected = try measure(input)
            return VerifiedFixture(input: input, expectedDigest: expected)
        }
    }
}

public func registerScaling<Input: Sendable>(
    _ baseName: String,
    sizes: [Int] = ScalingSchedule.linear,
    profile: BenchmarkProfile = .cpu,
    maxIterations: Int = 500,
    build: @escaping @Sendable (Int) throws -> Input,
    measure: @escaping @Sendable (Input) throws -> Digest,
) {
    for size in sizes {
        let name = "\(baseName)/n=\(size)"
        let configuration = profile.configuration(
            tags: ["size": String(size)],
            maxIterations: maxIterations,
        )
        Benchmark(name, configuration: configuration) { (benchmark: Benchmark, fixture: VerifiedFixture<Input>) throws in
            benchmark.startMeasurement()
            let digest = try measure(fixture.input)
            blackHole(digest)
            benchmark.stopMeasurement()
            verifyDigest(digest, expected: fixture.expectedDigest, label: name)
        } setup: {
            let input = try build(size)
            let expected = try measure(input)
            return VerifiedFixture(input: input, expectedDigest: expected)
        }
    }
}

public func registerAsyncRegimes<Input: Sendable>(
    _ baseName: String,
    profile: BenchmarkProfile = .async,
    maxIterations: Int = 200,
    build: @escaping @Sendable (Regime) async throws -> Input,
    measure: @escaping @Sendable (Input, (BenchmarkMetric, Int) -> Void) async throws -> Digest,
) {
    for regime in Regime.allCases {
        let name = "\(baseName)/\(regime.label)"
        let configuration = profile.configuration(
            tags: ["regime": regime.label],
            maxIterations: maxIterations,
        )
        Benchmark(name, configuration: configuration) { (benchmark: Benchmark, fixture: VerifiedFixture<Input>) async throws in
            benchmark.startMeasurement()
            let digest = try await measure(fixture.input) { metric, value in
                benchmark.measurement(metric, value)
            }
            blackHole(digest)
            benchmark.stopMeasurement()
            verifyDigest(digest, expected: fixture.expectedDigest, label: name)
        } setup: {
            let input = try await build(regime)
            let expected = try await measure(input) { _, _ in }
            return VerifiedFixture(input: input, expectedDigest: expected)
        }
    }
}
