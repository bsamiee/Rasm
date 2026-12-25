internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import os
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct FinishingColorMatch: ComputeEffect {
    public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public let histogramBins: Int
        public let maxSampleExtent: Int
        public let adaptation: Float

        public init(histogramBins: Int = 128, maxSampleExtent: Int = 64, adaptation: Float = 0.75) {
            self.histogramBins = max(2, histogramBins)
            self.maxSampleExtent = max(1, maxSampleExtent)
            self.adaptation = adaptation.isFinite ? simd_clamp(adaptation, 0, 1) : 0.75
        }
    }

    public let lattice: any MTLTexture
    public let strength: Float
    public let protection: (any MTLTexture)?

    private init(lattice: any MTLTexture, strength: Float, protection: (any MTLTexture)?) {
        self.lattice = lattice
        self.strength = strength.isFinite ? simd_clamp(strength, 0, 1) : 1
        self.protection = protection
    }

    public static func fit(
        source: any MTLTexture, reference: any MTLTexture, rounds: UInt8, size: UInt8, session: ComputeEffectSession, into graph: inout PassGraph, seed: UInt32 = 0,
        configuration: Configuration = .standard
    ) throws(RenderingError) -> Self {
        try RenderingError.require(2...128 ~= size, .parameters)
        let (side, bins) = (Int(size), configuration.histogramBins)
        let lattice = try session.makeTexture(width: side, height: side, pixelFormat: .rgba16Float, label: "Finishing.ColorMatch", depth: side)
        let scratch = try session.resources(of: Self.self, for: (side, bins), in: graph) { allocator throws(RenderingError) in
            (
                table: try allocator.texture(width: side, height: side, pixelFormat: .rgba16Float, label: "Finishing.ColorMatchScratch", depth: side),
                curve: try allocator.texture(width: bins, height: 1, pixelFormat: .r32Float, label: "Finishing.MatchQuantile"),
                histogram: try allocator.buffer(of: SIMD2<UInt32>.self, count: bins, label: "Finishing.MatchHistogram")
            )
        }
        try scratch.curve.validateWrite(inputs: [source, reference], device: graph.commandQueue.device, matchingSize: false)
        let iterations = configuration.adaptation > 0 ? Int(rounds) : 0
        let tables = iterations.isMultiple(of: 2) ? [scratch.table, lattice] : [lattice, scratch.table]
        let requested = SIMD2(min(configuration.maxSampleExtent, max(source.width, reference.width)), min(configuration.maxSampleExtent, max(source.height, reference.height)))
        let maximumSamples = Double(UInt32.max / UInt32(UInt8.max))
        let fraction = min(1, (maximumSamples / (Double(requested.x) * Double(requested.y))).squareRoot())
        let extent = SIMD2(max(1, UInt32(Double(requested.x) * fraction)), max(1, UInt32(Double(requested.y) * fraction)))
        let samples = Pass.Grid.threads(MTLSize(width: Int(extent.x), height: Int(extent.y), depth: 1))
        let histogram = Pass.Argument.buffer(scratch.histogram)
        let distributions: [Pass] =
            switch iterations {
            case 0: []
            default:
                try { () throws(RenderingError) in
                    let pipeline = try EffectLibrary.computePipeline("match_accumulate", device: graph.commandQueue.device)
                    let grid = Pass.Grid.threadgroups(MTLSize(width: 2, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
                    return (0..<iterations).flatMap { round in
                        let record = Pass.Argument.value(ColorMatchRecord(samples: extent, bins: UInt32(bins), round: UInt32(round), seed: seed, adaptation: configuration.adaptation))
                        let current = tables[round % 2]
                        return [
                            Pass.fill(scratch.histogram, range: 0..<scratch.histogram.length, value: 0),
                            EffectLibrary.pass("match_sample", textures: [source, reference, current], buffers: [histogram, record], grid: samples),
                            Pass(pipeline: pipeline, bindings: Pass.bindings(buffers: [histogram, record]), grid: grid),
                            EffectLibrary.pass("match_curve", textures: [scratch.curve], buffers: [histogram]),
                            EffectLibrary.pass("match_remap", textures: [tables[(round + 1) % 2], current, scratch.curve], buffers: [record])
                        ]
                    }
                }()
            }
        let smooth = EffectLibrary.pass("match_smooth", textures: [lattice, scratch.table])
        try EffectLibrary.encode([EffectLibrary.pass("match_identity", textures: [tables[0]])] + distributions + [smooth], into: &graph)
        return Self(lattice: lattice, strength: 1, protection: nil)
    }

    public var size: Int { lattice.width }

    public func applied(strength: Float, protection: (any MTLTexture)? = nil) -> Self { Self(lattice: lattice, strength: strength, protection: protection) }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateWrite(inputs: [source, protection].compactMap(\.self), device: device)
        try RenderingError.require(lattice.device === device, .sameDevice)
        let pass = EffectLibrary.pass("match_apply", textures: [destination, source, lattice, protection], buffers: [.value(strength)])
        try EffectLibrary.encode([pass], into: &graph)
    }
}

public struct FinishingStipple: ComputeEffect, Equatable {
    public let dotCount: Int
    public let radius: ClosedRange<Float>
    public let rounds: UInt8
    public let seed: UInt32
    public let ink: Color
    public let paper: Color
    public let jitter: Float
    public let relaxation: Float
    public let densityPower: Float
    public let faintDotThreshold: Float

    public init(
        dotCount: Int, radius: ClosedRange<Float>, rounds: UInt8, ink: Color, paper: Color, seed: UInt32 = 0, jitter: Float = 0.7, relaxation: Float = 0.85, densityPower: Float = 1,
        faintDotThreshold: Float = 0.12
    ) throws(RenderingError) {
        try RenderingError.require(dotCount > 0 && radius.lowerBound >= 0 && radius.upperBound.isFinite, .parameters)
        try RenderingError.require(rounds <= 64, .capacity(Int(rounds), limit: 64))
        try RenderingError.require(densityPower.isFinite && densityPower > 0 && [jitter, relaxation, faintDotThreshold].allSatisfy { 0...1 ~= $0 }, .parameters)
        self.dotCount = dotCount
        self.radius = radius
        self.rounds = rounds
        self.seed = seed
        self.ink = ink
        self.paper = paper
        self.jitter = jitter
        self.relaxation = relaxation
        self.densityPower = densityPower
        self.faintDotThreshold = faintDotThreshold
    }

    public var authoredColors: Set<Color> { [ink, paper] }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let (width, height) = (source.width, source.height)
        let pixels = width * height
        try RenderingError.require(dotCount <= pixels, .capacity(dotCount, limit: pixels))
        let mostRounds = max(1, (1 << 27) / max(1, pixels))
        try RenderingError.require(Int(rounds) <= mostRounds, .capacity(Int(rounds), limit: mostRounds))
        let storage = try session.resources(of: Self.self, for: (width, height, dotCount, seed, jitter), in: graph) { allocator throws(RenderingError) in
            (
                hasDots: OSAllocatedUnfairLock(initialState: false), positions: try allocator.buffer(of: SIMD2<Float>.self, count: dotCount, label: "Finishing.StippleSeeds"),
                cells: try allocator.buffer(of: UInt32.self, count: pixels, label: "Finishing.StippleIndex"),
                sums: try allocator.buffer(of: UInt32.self, count: dotCount * 6, label: "Finishing.StippleSums")
            )
        }
        let (seedTarget, neighbors, field) = try EffectLibrary.jumpFlood(width: width, height: height, session: session, in: graph)
        let columns = min(width, max(1 + (dotCount - 1) / height, Int((Double(dotCount) * Double(width) / Double(height)).squareRoot().rounded(.up))))
        let maximum = Float(max(width, height))
        let record = Pass.Argument.value(
            StippleRecord(
                ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
                paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), image: SIMD2(UInt32(width), UInt32(height)),
                grid: SIMD2(UInt32(columns), UInt32(1 + (dotCount - 1) / columns)), radius: SIMD2(min(radius.lowerBound, maximum), min(radius.upperBound, maximum)), seed: seed, jitter: jitter,
                relaxation: relaxation, densityPower: densityPower, faintDotThreshold: faintDotThreshold))
        let (positions, cells, sums) = (Pass.Argument.buffer(storage.positions), Pass.Argument.buffer(storage.cells), Pass.Argument.buffer(storage.sums))
        let dots = Pass.Grid.threads(MTLSize(width: dotCount, height: 1, depth: 1))
        let flood =
            [
                Pass.fill(storage.cells, range: 0..<storage.cells.length, value: .max), EffectLibrary.pass("stipple_stamp", buffers: [cells, positions, record], grid: dots),
                EffectLibrary.pass("stipple_cells", textures: [seedTarget], buffers: [cells])
            ] + neighbors
        let gather = [
            Pass.fill(storage.sums, range: 0..<storage.sums.length, value: 0),
            EffectLibrary.pass("stipple_measure", textures: [source, field], buffers: [cells, sums, record], grid: .threads(MTLSize(width: width, height: height, depth: 1))),
            EffectLibrary.pass("stipple_centroid", buffers: [positions, sums, cells, record], grid: dots)
        ]
        let round = flood + gather
        let settling = [EffectLibrary.pass("stipple_initialize", buffers: [positions, record], grid: dots)] + repeatElement(round, count: max(0, Int(rounds) - 1)).joined()
        switch (context.frameTiming, storage.hasDots.withLock { $0 }) {
        case (nil, _): try EffectLibrary.encode(settling, into: &graph)
        case (.some, true): ()
        case (.some, false):
            try graph.prepare(storage.positions, onSubmission: { storage.hasDots.withLock { $0 = true } }) { graph throws(RenderingError) in try EffectLibrary.encode(settling, into: &graph) }
        }
        let paint = EffectLibrary.pass("stipple_dots", textures: [destination, source, field], buffers: [cells, positions, record])
        try EffectLibrary.encode((rounds > 0 ? round : []) + flood + [paint], into: &graph)
    }
}
