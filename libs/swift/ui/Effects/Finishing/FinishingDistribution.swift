internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FinishingColorMatch: ComputeEffect {
    public struct Configuration: Equatable, Sendable {
        public var histogramBins: Int
        public var maxSampleExtent: Int

        public static let standard = Self()

        public init(histogramBins: Int = 128, maxSampleExtent: Int = 64) {
            self.histogramBins = max(2, histogramBins)
            self.maxSampleExtent = max(1, maxSampleExtent)
        }
    }

    private struct Scratch: Sendable {
        let table: any MTLTexture
        let curve: any MTLTexture
        let histogram: any MTLBuffer
    }

    public let lattice: any MTLTexture
    public let strength: Float
    public let protection: (any MTLTexture)?
    public var size: Int { lattice.width }

    private init(lattice: any MTLTexture, strength: Float, protection: (any MTLTexture)?) {
        self.lattice = lattice
        self.strength = strength.isFinite ? simd_clamp(strength, 0, 1) : 1
        self.protection = protection
    }

    public func applied(strength: Float, protection: (any MTLTexture)? = nil) -> Self { Self(lattice: lattice, strength: strength, protection: protection) }

    public static func fit(
        source: any MTLTexture, reference: any MTLTexture, rounds: UInt8, size: UInt8, session: ComputeEffectSession, into graph: inout PassGraph, seed: UInt32 = 0,
        configuration: Configuration = .standard
    ) throws(RenderingError) -> Self {
        try RenderingError.require(2...128 ~= size, .parameters)
        let (side, bins) = (Int(size), configuration.histogramBins)
        let table: (String) throws(RenderingError) -> any MTLTexture = { label throws(RenderingError) in
            try session.makeTexture(width: side, height: side, pixelFormat: .rgba16Float, label: label, depth: side)
        }
        let scratch = try session.resources(of: Self.self, for: (side, bins), in: graph) { () throws(RenderingError) in
            Scratch(
                table: try table("Finishing.ColorMatchScratch"), curve: try session.makeTexture(width: bins, height: 1, pixelFormat: .r32Float, label: "Finishing.MatchQuantile"),
                histogram: try session.makeBuffer(length: 2 * bins * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.MatchHistogram"))
        }
        let lattice = try table("Finishing.ColorMatch")
        try scratch.curve.validateWrite(inputs: [source, reference], device: graph.commandQueue.device, matchingSize: false)
        let tables = rounds.isMultiple(of: 2) ? [scratch.table, lattice] : [lattice, scratch.table]
        let extent = SIMD2(UInt32(min(configuration.maxSampleExtent, max(source.width, reference.width))), UInt32(min(configuration.maxSampleExtent, max(source.height, reference.height))))
        let samples = Pass.Grid.threads(MTLSize(width: Int(extent.x), height: Int(extent.y), depth: 1))
        let histogram = Pass.Argument.buffer(scratch.histogram)
        let distributions = (0..<Int(rounds)).flatMap { round in
            let record = Pass.Argument.value(ColorMatchRecord(samples: extent, bins: UInt32(bins), round: UInt32(round), seed: seed))
            let current = tables[round % 2]
            return [
                Pass.fill(scratch.histogram, range: 0..<scratch.histogram.length, value: 0),
                EffectLibrary.pass("match_sample", textures: [source, reference, current], buffers: [histogram, record], grid: samples),
                EffectLibrary.pass("match_accumulate", buffers: [histogram, record], grid: .threads(MTLSize(width: 2, height: 1, depth: 1))),
                EffectLibrary.pass("match_curve", textures: [scratch.curve], buffers: [histogram]),
                EffectLibrary.pass("match_remap", textures: [tables[(round + 1) % 2], current, scratch.curve], buffers: [record])
            ]
        }
        let smooth = EffectLibrary.pass("match_smooth", textures: [lattice, scratch.table])
        try EffectLibrary.encode([EffectLibrary.pass("match_identity", textures: [tables[0]])] + distributions + [smooth], into: &graph)
        return Self(lattice: lattice, strength: 1, protection: nil)
    }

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
    private struct Storage: Sendable {
        let positions: any MTLBuffer
        let arguments: any MTLBuffer
        let cells: any MTLBuffer
        let sums: any MTLBuffer
    }

    public let dotCount: Int
    public let radius: ClosedRange<Float>
    public let rounds: UInt8
    public let seed: UInt32
    public let ink: Color
    public let paper: Color

    public init(dotCount: Int, radius: ClosedRange<Float>, rounds: UInt8, ink: Color, paper: Color, seed: UInt32 = 0) throws(RenderingError) {
        try RenderingError.require(dotCount > 0 && radius.lowerBound >= 0 && radius.upperBound.isFinite, .parameters)
        self.dotCount = dotCount
        self.radius = radius
        self.rounds = rounds
        self.seed = seed
        self.ink = ink
        self.paper = paper
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let (width, height) = (source.width, source.height)
        let pixels = width * height
        try RenderingError.require(dotCount <= pixels, .capacity(dotCount, limit: pixels))
        let storage = try session.resources(of: Self.self, for: (width, height, dotCount, seed), in: graph) { () throws(RenderingError) in
            let word = MemoryLayout<UInt32>.stride
            return Storage(
                positions: try session.makeBuffer(length: dotCount * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate, label: "Finishing.StippleSeeds"),
                arguments: try session.seedArguments(MTLSize(width: dotCount, height: 1, depth: 1), label: "Finishing.StippleArguments"),
                cells: try session.makeBuffer(length: pixels * word, options: .storageModePrivate, label: "Finishing.StippleIndex"),
                sums: try session.makeBuffer(length: dotCount * 6 * word, options: .storageModePrivate, label: "Finishing.StippleSums"))
        }
        let (seedTarget, neighbors, field) = try EffectLibrary.jumpFlood(width: width, height: height, session: session, in: graph)
        let columns = min(width, max((dotCount + height - 1) / height, Int((Double(dotCount) * Double(width) / Double(height)).squareRoot().rounded(.up))))
        let maximum = Float(max(width, height))
        let record = Pass.Argument.value(
            StippleRecord(
                ink: EffectDraw.stored(context.resolveRGBA(ink), in: context, for: destination.pixelFormat),
                paper: EffectDraw.stored(context.resolveRGBA(paper), in: context, for: destination.pixelFormat), image: SIMD2(UInt32(width), UInt32(height)),
                grid: SIMD2(UInt32(columns), UInt32((dotCount + columns - 1) / columns)), radius: SIMD2(min(radius.lowerBound, maximum), min(radius.upperBound, maximum)), seed: seed))
        let (positions, cells, sums) = (Pass.Argument.buffer(storage.positions), Pass.Argument.buffer(storage.cells), Pass.Argument.buffer(storage.sums))
        let dots = Pass.Grid.threads(MTLSize(width: dotCount, height: 1, depth: 1))
        let flood =
            [
                Pass.fill(storage.cells, range: 0..<storage.cells.length, value: .max), EffectLibrary.pass("stipple_stamp", buffers: [cells, positions, record], grid: dots),
                EffectLibrary.pass("stipple_cells", textures: [seedTarget], buffers: [cells])
            ] + neighbors
        let gather = [
            Pass.fill(storage.sums, range: 0..<storage.sums.length, value: 0),
            EffectLibrary.pass("stipple_measure", textures: [source, field], buffers: [cells, sums], grid: .threads(MTLSize(width: width, height: height, depth: 1))),
            EffectLibrary.pass("stipple_centroid", buffers: [positions, sums, cells, record], grid: dots)
        ]
        let initialize = EffectLibrary.seed("stipple_initialize", arguments: storage.arguments, buffers: [positions, record])
        let paint = EffectLibrary.pass("stipple_dots", textures: [destination, source, field], buffers: [cells, positions, record])
        try EffectLibrary.encode([initialize] + repeatElement(flood + gather, count: Int(rounds)).joined() + flood + [paint], into: &graph, retiring: storage.arguments)
    }
}
