internal import EffectsLayout
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct FinishingColorMatch: ComputeEffect {
    public let match: ImageColorMatch
    public let settings: ColorMatchParameters
    public let protection: (any MTLTexture)?

    public init(_ match: ImageColorMatch, settings: ColorMatchParameters = ImageColorMatch.standard, protection: (any MTLTexture)? = nil) {
        (self.match, self.settings, self.protection) = (match, settings, protection)
    }

    public static func fit(source: any MTLTexture, references: [any MTLTexture], rounds: Int = 12, side: Int = 25, seed: UInt32 = 0, into graph: inout PassGraph) throws(RenderingError) -> Self {
        let match = try ImageColorMatch(source: source, references: references, side: side, rounds: rounds, seed: seed)
        try EffectLibrary.encode(match.fitting, into: &graph)
        return Self(match)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, protection].compactMap(\.self), device: graph.commandQueue.device)
        try EffectLibrary.encode([match.pass(from: source, into: destination, settings: settings, protection: protection)], into: &graph)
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
        let storage = try session.resources(of: Self.self, for: (width, height, dotCount), in: graph) { allocator throws(RenderingError) in
            (
                positions: try allocator.buffer(of: SIMD2<Float>.self, count: dotCount, label: "Finishing.StippleSeeds"),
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
        let initialize = EffectLibrary.pass("stipple_initialize", buffers: [positions, record], grid: dots)
        let paint = EffectLibrary.pass("stipple_dots", textures: [destination, source, field], buffers: [cells, positions, record])
        try EffectLibrary.encode([initialize] + repeatElement(flood + gather, count: Int(rounds)).joined() + flood + [paint], into: &graph)
    }
}
