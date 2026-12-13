@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct FinishingColorMatch: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var histogramBins: Int
        public var maxSampleExtent: Int

        public static let standard = Self()

        public init(histogramBins: Int = 128, maxSampleExtent: Int = 64) {
            self.histogramBins = max(2, histogramBins)
            self.maxSampleExtent = max(1, maxSampleExtent)
        }
    }

    public let lattice: any MTLTexture
    public var size: Int { lattice.width }

    public static func fit(
        source: any MTLTexture, reference: any MTLTexture, rounds: UInt8, size: UInt8, into graph: inout PassGraph, seed: UInt32 = 0, configuration: Configuration = .standard
    ) throws(RenderingError) -> Self {
        try RenderingError.require((2...128).contains(size), .parameters)
        let side = Int(size)
        let allocator = ComputeEffectSession(device: graph.commandQueue.device)
        let tables = try (0..<2).map { index throws(RenderingError) in
            try allocator.makeTexture(width: side, height: side * side, pixelFormat: .rgba32Float, label: "Finishing.ColorMatch.\(index)")
        }
        try FinishingPass.validate(output: tables[0], source: [source, reference], in: graph, matchingSize: false)
        let bins = configuration.histogramBins
        let curve = try allocator.makeTexture(width: bins, height: 1, pixelFormat: .r32Float, label: "Finishing.MatchQuantile")
        let histogram = try allocator.makeBuffer(length: 2 * bins * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.MatchHistogram")
        let sampleSize = SIMD2<UInt32>(
            UInt32(min(configuration.maxSampleExtent, max(source.width, reference.width))), UInt32(min(configuration.maxSampleExtent, max(source.height, reference.height))))
        let samples = Pass.Grid.threads(MTLSize(width: Int(sampleSize.x), height: Int(sampleSize.y), depth: 1))
        let prepare = EffectLibrary.pass("finishing_match_identity", textures: [tables[0]])
        let distributions: [[Pass]] = (0..<Int(rounds)).map { index in
            let uniforms = Pass.Argument.array([SIMD4(sampleSize.x, sampleSize.y, UInt32(index), seed), SIMD4(UInt32(bins), 0, 0, 0)])
            let current = tables[index % 2]
            return [
                EffectLibrary.pass("finishing_match_clear", buffers: [.buffer(histogram)], grid: .threads(MTLSize(width: 2 * bins, height: 1, depth: 1))),
                EffectLibrary.pass("finishing_match_sample", textures: [source, reference, current], buffers: [.buffer(histogram), uniforms], grid: samples),
                EffectLibrary.pass("finishing_match_curve", textures: [curve], buffers: [.buffer(histogram)]),
                EffectLibrary.pass("finishing_match_remap", textures: [tables[(index + 1) % 2], current, curve], buffers: [uniforms])
            ]
        }
        let current = tables[Int(rounds) % 2]
        let filtered = tables[(Int(rounds) + 1) % 2]
        let smooth = EffectLibrary.pass("finishing_match_smooth", textures: [filtered, current])
        try EffectLibrary.encode([prepare] + Array(distributions.joined()) + [smooth], into: &graph)
        return Self(lattice: filtered)
    }

    public func apply(source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, strength: Float = 1, protection: (any MTLTexture)? = nil) throws(RenderingError) {
        try RenderingError.require(strength.isFinite, .parameters)
        try FinishingPass.validate(output: output, source: [lattice], in: graph, matchingSize: false)
        let images = [source, protection ?? source]
        try FinishingPass.validate(output: output, source: images, in: graph)
        let pass = EffectLibrary.pass(
            "finishing_match_apply", textures: [output, source, lattice, images[1]], buffers: [.value(SIMD4(simd_clamp(strength, 0, 1), protection == nil ? 0 : 1, 0, 0))])
        try EffectLibrary.encode([pass], into: &graph)
    }
}

public struct FinishingStipple: Equatable, Sendable {
    public let dotCount: Int
    public let radius: ClosedRange<Float>
    public let rounds: UInt8
    public let seed: UInt32
    public let ink: Color
    public let paper: Color

    public init(dotCount: Int, radius: ClosedRange<Float>, rounds: UInt8, ink: Color, paper: Color, seed: UInt32 = 0) {
        precondition(dotCount > 0 && radius.lowerBound.isFinite && radius.upperBound.isFinite && radius.lowerBound >= 0)
        self.dotCount = dotCount
        self.radius = radius
        self.rounds = rounds
        self.seed = seed
        self.ink = ink
        self.paper = paper
    }

    // --- [ENCODING]

    public func encode(source: any MTLTexture, to output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        try FinishingPass.validate(output: output, source: [source], in: graph)
        let width = source.width
        let height = source.height
        let pixels = width * height
        try RenderingError.require(session.device === source.device, .sameDevice)
        try RenderingError.require(pixels <= Int(UInt32.max), .capacity(pixels, limit: Int(UInt32.max)))
        try RenderingError.require(dotCount <= pixels, .capacity(dotCount, limit: pixels))
        let allocation = try session.resources(of: Self.self, for: (width, height, dotCount, seed), in: graph) { () throws(RenderingError) in
            SeedStorage(
                positions: try session.makeBuffer(length: dotCount * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate, label: "Finishing.StippleSeeds"),
                marker: try session.initializationMarker(label: "Finishing.StippleInitialized"))
        }
        let cells = try session.makeBuffer(length: pixels * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.StippleIndex")
        let sums = try session.makeBuffer(length: dotCount * 6 * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.StippleSums")
        let labels = try (0..<2).map { index throws(RenderingError) in try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.StippleVoronoi.\(index)")
        }
        let columns = min(width, max((dotCount + height - 1) / height, Int((Double(dotCount) * Double(width) / Double(height)).squareRoot().rounded(.up))))
        let rows = (dotCount + columns - 1) / columns
        let parameters = Pass.Argument.array([SIMD4(UInt32(width), UInt32(height), 0, seed), SIMD4(UInt32(columns), UInt32(rows), 0, 0)])
        let maximumRadius = Float(max(width, height))
        let style = Pass.Argument.array([SIMD4(min(radius.lowerBound, maximumRadius), min(radius.upperBound, maximumRadius), 0, 0), FinishingPass.premultiplied(ink, context), FinishingPass.premultiplied(paper, context)])
        let dotGrid = Pass.Grid.threads(MTLSize(width: dotCount, height: 1, depth: 1))
        let initialize = EffectLibrary.pass("finishing_stipple_initialize", buffers: [.buffer(allocation.positions), .buffer(allocation.marker), parameters], grid: dotGrid)
        let scatter: [Pass] = [
            EffectLibrary.pass("finishing_stipple_clear_grid", buffers: [.buffer(cells)], grid: .threads(MTLSize(width: pixels, height: 1, depth: 1))),
            EffectLibrary.pass("finishing_stipple_stamp", buffers: [.buffer(cells), .buffer(allocation.positions), parameters], grid: dotGrid),
            EffectLibrary.pass("finishing_stipple_cells", textures: [labels[0]], buffers: [.buffer(cells)])
        ]
        let exponent = Int.bitWidth - (max(width, height) - 1).leadingZeroBitCount
        let strides = (0..<exponent).reversed().map { Int32(1) << $0 } + (exponent > 0 ? [1] : [])
        let neighbors = strides.enumerated().map { index, stride in
            EffectLibrary.pass("field_jump_flood", textures: [labels[(index + 1) % 2], labels[index % 2]], buffers: [.value(stride)])
        }
        let field = labels[neighbors.count % 2]
        let gather: [Pass] = [
            EffectLibrary.pass("finishing_stipple_clear_sums", buffers: [.buffer(sums)], grid: .threads(MTLSize(width: dotCount * 6, height: 1, depth: 1))),
            EffectLibrary.pass("finishing_stipple_measure", textures: [source, field], buffers: [.buffer(cells), .buffer(sums)], grid: .threads(MTLSize(width: width, height: height, depth: 1))),
            EffectLibrary.pass("finishing_stipple_centroid", buffers: [.buffer(allocation.positions), .buffer(sums), .buffer(cells), parameters], grid: dotGrid)
        ]
        let flood = scatter + neighbors
        let round = flood + gather
        let paint = EffectLibrary.pass("finishing_stipple_dots", textures: [output, source, field], buffers: [.buffer(cells), .buffer(allocation.positions), style])
        let iterations = Array(repeating: round, count: Int(rounds)).joined()
        try EffectLibrary.encode([initialize] + Array(iterations) + flood + [paint], into: &graph, marking: allocation.marker)
    }

    private struct SeedStorage: Sendable {
        let positions: any MTLBuffer
        let marker: any MTLBuffer
    }
}
