internal import simd
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FinishingColorMatch: Sendable {
    public let lattice: any MTLTexture
    public var size: Int { lattice.width }

    public static func fit(
        source: any MTLTexture, reference: any MTLTexture, rounds: UInt8, size: UInt8, into graph: inout PassGraph, seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) -> Self {
        try FinishingPass.require((2...128).contains(size), "Color match")
        let side = Int(size)
        let allocator = ComputeEffectSession(device: graph.commandQueue.device)
        let tables = try (0..<2).map { index throws(DomainError<MetalPipelineReason>) in
            try allocator.makeTexture(width: side, height: side * side, pixelFormat: .rgba32Float, label: "Finishing.ColorMatch.\(index)")
        }
        try FinishingPass.validate(output: tables[0], source: [source, reference], in: graph, matchingSize: false)
        let bins = 128
        let curve = try allocator.makeTexture(width: bins, height: 1, pixelFormat: .r32Float, label: "Finishing.MatchQuantile")
        let histogram = try allocator.makeBuffer(length: 2 * bins * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.MatchHistogram")
        let sampleSize = SIMD2<UInt32>(UInt32(min(64, max(source.width, reference.width))), UInt32(min(64, max(source.height, reference.height))))
        let samples = MTLSize(width: Int(sampleSize.x), height: Int(sampleSize.y), depth: 1)
        let prepare = ProceduralDispatch("finishing_match_identity", output: tables[0])
        let distributions = try (0..<Int(rounds)).map { index throws(DomainError<MetalPipelineReason>) -> [ProceduralDispatch] in
            let uniforms: [SIMD4<UInt32>] = [SIMD4(sampleSize.x, sampleSize.y, UInt32(index), seed), SIMD4(UInt32(bins), 0, 0, 0)]
            let address = try graph.scratch.allocate(uniforms.span).gpuAddress
            let current = tables[index % 2]
            return [
                FinishingPass.dispatch("finishing_match_clear", buffers: [.buffer(histogram)], writes: [histogram], width: 2 * bins),
                ProceduralDispatch(
                    "finishing_match_sample", textures: [source, reference, current], buffers: [.buffer(histogram), .address(address)], reads: [source, reference, current, histogram],
                    writes: [histogram], grid: samples), ProceduralDispatch("finishing_match_curve", output: curve, buffers: [.buffer(histogram)], reads: [histogram]),
                ProceduralDispatch("finishing_match_remap", output: tables[(index + 1) % 2], inputs: [current, curve], buffers: [.address(address)])
            ]
        }
        let current = tables[Int(rounds) % 2]
        let filtered = tables[(Int(rounds) + 1) % 2]
        let smooth = ProceduralDispatch("finishing_match_smooth", output: filtered, inputs: [current])
        try ProceduralDispatch.encode([prepare] + Array(distributions.joined()) + [smooth], into: &graph)
        return Self(lattice: filtered)
    }

    public func apply(source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, strength: Float = 1, protection: (any MTLTexture)? = nil) throws(DomainError<MetalPipelineReason>)
    {
        try FinishingPass.require(strength.isFinite, "Color match")
        try FinishingPass.validate(output: output, source: [lattice], in: graph, matchingSize: false)
        let images = [source, protection ?? source]
        try FinishingPass.encode(
            "finishing_match_apply", to: output, from: [source, lattice, images[1]], uniforms: [SIMD4(simd_clamp(strength, 0, 1), protection == nil ? 0 : 1, 0, 0)], into: &graph, aligned: images)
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

    public func encode(
        source: any MTLTexture, to output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph, context: EffectContext = .idle
    ) throws(DomainError<MetalPipelineReason>) {
        try FinishingPass.validate(output: output, source: [source], in: graph)
        let width = source.width
        let height = source.height
        let pixels = width * height
        try FinishingPass.require(dotCount <= pixels && pixels <= Int(UInt32.max) && session.device === source.device, "Stipple")
        let allocation = try session.resources(of: Self.self, for: (width, height, dotCount, seed), by: ==, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            SeedStorage(
                positions: try session.makeBuffer(length: dotCount * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate, label: "Finishing.StippleSeeds"),
                marker: try session.initializationMarker(label: "Finishing.StippleInitialized"))
        }
        let cells = try session.makeBuffer(length: pixels * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.StippleIndex")
        let sums = try session.makeBuffer(length: dotCount * 6 * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Finishing.StippleSums")
        let labels = try (0..<2).map { index throws(DomainError<MetalPipelineReason>) in
            try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.StippleVoronoi.\(index)")
        }
        let columns = min(width, max((dotCount + height - 1) / height, Int((Double(dotCount) * Double(width) / Double(height)).squareRoot().rounded(.up))))
        let rows = (dotCount + columns - 1) / columns
        let dimensions = [SIMD4(UInt32(width), UInt32(height), 0, seed), SIMD4(UInt32(columns), UInt32(rows), 0, 0)]
        let parameters = try graph.scratch.allocate(dimensions.span).gpuAddress
        let maximumRadius = Float(max(width, height))
        let color = [SIMD4(min(radius.lowerBound, maximumRadius), min(radius.upperBound, maximumRadius), 0, 0), FinishingPass.premultiplied(ink, context), FinishingPass.premultiplied(paper, context)]
        let style = try graph.scratch.allocate(color.span).gpuAddress
        let initialize = FinishingPass.dispatch(
            "finishing_stipple_initialize", buffers: [.buffer(allocation.positions), .buffer(allocation.marker), .address(parameters)], writes: [allocation.positions], width: dotCount,
            reads: [allocation.positions, allocation.marker])
        let scatter: [ProceduralDispatch] = [
            FinishingPass.dispatch("finishing_stipple_clear_grid", buffers: [.buffer(cells)], writes: [cells], width: pixels),
            FinishingPass.dispatch(
                "finishing_stipple_stamp", buffers: [.buffer(cells), .buffer(allocation.positions), .address(parameters)], writes: [cells], width: dotCount, reads: [cells, allocation.positions]),
            ProceduralDispatch("finishing_stipple_cells", output: labels[0], buffers: [.buffer(cells)], reads: [cells])
        ]
        let exponent = Int.bitWidth - (max(width, height) - 1).leadingZeroBitCount
        let strides = (0..<exponent).reversed().map { Int32(1) << $0 } + (exponent > 0 ? [1] : [])
        let neighbors = try strides.enumerated().map { index, stride throws(DomainError<MetalPipelineReason>) in
            let step = try graph.scratch.allocate(stride).gpuAddress
            return ProceduralDispatch("field_jump_flood", output: labels[(index + 1) % 2], inputs: [labels[index % 2]], buffers: [.address(step)])
        }
        let field = labels[neighbors.count % 2]
        let gather = [
            FinishingPass.dispatch("finishing_stipple_clear_sums", buffers: [.buffer(sums)], writes: [sums], width: dotCount * 6),
            ProceduralDispatch(
                "finishing_stipple_measure", textures: [source, field], buffers: [.buffer(cells), .buffer(sums)], reads: [source, field, cells, sums], writes: [sums],
                grid: MTLSize(width: width, height: height, depth: 1)),
            FinishingPass.dispatch(
                "finishing_stipple_centroid", buffers: [.buffer(allocation.positions), .buffer(sums), .buffer(cells), .address(parameters)], writes: [allocation.positions], width: dotCount,
                reads: [allocation.positions, sums, cells])
        ]
        let flood = scatter + neighbors
        let round = flood + gather
        let paint = ProceduralDispatch(
            "finishing_stipple_dots", output: output, inputs: [source, field], buffers: [.buffer(cells), .buffer(allocation.positions), .address(style)], reads: [cells, allocation.positions])
        let iterations = Array(repeating: round, count: Int(rounds)).joined()
        try ProceduralDispatch.encode([initialize] + Array(iterations) + flood + [paint], into: &graph, marking: allocation.marker)
    }

    private struct SeedStorage: Sendable {
        let positions: any MTLBuffer
        let marker: any MTLBuffer
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FinishingPass {
    fileprivate static func dispatch(_ function: String, buffers: [BufferBinding], writes: [any MTLAllocation], width: Int, reads: [any MTLAllocation] = []) -> ProceduralDispatch {
        ProceduralDispatch(function, textures: [], buffers: buffers, reads: reads, writes: writes, grid: MTLSize(width: width, height: 1, depth: 1))
    }
}
