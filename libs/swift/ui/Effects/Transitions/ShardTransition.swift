public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ShardTransition: Equatable, Sendable {
    public let count: Int
    public let impact: UnitPoint
    public let spin: Angle
    public let gravity: CGFloat
    public let spread: CGFloat
    public let edge: Color
    public let pieces: Scatter
    public let concentration: Double

    public init(
        count: Int = 48, impact: UnitPoint = .center, spin: Angle = .degrees(105), gravity: CGFloat = 360, spread: CGFloat = 170, edge: Color = .white.opacity(0.4), seed: UInt32 = 1,
        density: Varying = 1, evenness: Double = 0.25, concentration: Double = 0.58
    ) {
        self.count = min(max(2, count), 256)
        self.impact = impact
        self.spin = spin
        self.gravity = gravity
        self.spread = spread
        self.edge = edge
        let cell = 1 / Double(ceil(sqrt(Double(self.count))))
        self.pieces = Scatter(spacing: cell, size: Varying(cell), density: density, evenness: evenness, seed: seed)
        self.concentration = min(max(0, concentration), 1)
    }

    public struct Prepared: Sendable {
        fileprivate static let workingFormat = MTLPixelFormat.rgba16Float
        fileprivate let settings: ShardTransition
        fileprivate let pipeline: any MTLRenderPipelineState
        fileprivate let resolvePipeline: any MTLRenderPipelineState
        fileprivate let pixelFormat: MTLPixelFormat
        fileprivate let vertices: any MTLBuffer
        fileprivate let vertexCount: Int

        internal func encode(
            from source: any MTLTexture, to destination: (any MTLTexture)?, into output: any MTLTexture, frame: TransitionFrame, context: EffectContext, graph: inout PassGraph
        ) throws(RenderingError) {
            let textures = [source, destination].compactMap(\.self)
            let device = graph.commandQueue.device
            try RenderingError.require(output.device === device && vertices.device === device && textures.allSatisfy { input in input.device === device }, .sameDevice)
            try RenderingError.require(output.textureType == .type2D, .textureType(output.textureType))
            try RenderingError.require(output.pixelFormat == pixelFormat, .pixelFormat(output.pixelFormat))
            try RenderingError.require(output.sampleCount == 1, .sampleCount(output.sampleCount))
            try RenderingError.require(output.storageMode != .memoryless, .storageMode(output.storageMode))
            try RenderingError.require(output.usage.isEmpty || output.usage.contains(.renderTarget), .textureUsage(output.usage))
            switch textures.first(where: { input in input.textureType != .type2D }) {
            case let invalid?: throw .init(.unmet(.textureType(invalid.textureType)))
            case nil: ()
            }
            switch textures.first(where: { input in input.storageMode == .memoryless }) {
            case let invalid?: throw .init(.unmet(.storageMode(invalid.storageMode)))
            case nil: ()
            }
            switch textures.first(where: { input in input.isFramebufferOnly || (!input.usage.isEmpty && !input.usage.contains(.shaderRead)) }) {
            case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
            case nil: ()
            }
            try RenderingError.require(!textures.contains { input in StorageIdentity.overlaps(input, output) }, .disjointStorage)
            let record = ShardBreak(
                edge: context.resolveLinearSRGB(settings.edge), extent: SIMD2(Float(output.width), Float(output.height)), spin: Float(settings.spin.radians), gravity: Float(max(0, settings.gravity)),
                spread: Float(max(0, settings.spread)), frame: frame)
            let scratch = try graph.scratch.allocate(record)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.workingFormat, width: output.width, height: output.height, mipmapped: false)
            descriptor.storageMode = .memoryless
            descriptor.usage = .renderTarget
            let working = try device.texture(descriptor)
            let moving = frame.progress > 0 && frame.progress < 1
            let endpoint: (any MTLTexture)? = moving ? nil : frame.progress <= 0 ? source : destination
            let rasterTable: (any MTL4ArgumentTable)? = moving ? try graph.argumentTable(buffers: [scratch.binding, .buffer(vertices, offset: 0)], textures: [source, destination]) : nil
            let resolveTable = try graph.argumentTable(buffers: [scratch.binding], textures: [endpoint])
            let pass = MTL4RenderPassDescriptor.color(output, load: .dontCare)
            pass.colorAttachments[1].texture = working
            pass.colorAttachments[1].loadAction = .clear
            pass.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[1].storeAction = .dontCare
            let usages: [PassResourceUsage] =
                [PassResourceUsage(resource: scratch.buffer, access: .read(stages: moving ? [.vertex, .fragment] : .fragment))]
                + (moving ? [PassResourceUsage(resource: vertices, access: .read(stages: .vertex))] : [])
                + (moving ? textures : [endpoint].compactMap(\.self)).map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
            try graph.renderPass(descriptor: pass, label: "Shard break", usages: usages) { scope in
                switch rasterTable {
                case let table?:
                    scope.setRenderPipelineState(pipeline)
                    scope.setArgumentTable(table, atStages: [.vertex, .fragment])
                    scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: vertexCount + 3)
                case nil: ()
                }
                scope.setRenderPipelineState(resolvePipeline)
                scope.setArgumentTable(resolveTable, atStages: .fragment)
                scope.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }
    }

    @concurrent public func prepare(
        in library: PipelineLibrary, pixelFormat: MTLPixelFormat, image: (any MTLTexture)? = nil, context: EffectContext = EffectContext(destination: .sRGB)
    ) async throws(RenderingError) -> Prepared {
        try RenderingError.require(pieces.picture == nil && !pieces.needsLight || image != nil, .requiredInput)
        let points = try library.device.buffer(of: SIMD4<Float>.self, count: count, options: .storageModeShared)
        let encoding = image.map { context.destination.stored(in: $0.pixelFormat).displayEncoding } ?? DisplayEncoding.srgb
        let placement = EffectLibrary.pass(
            "shard_sites", textures: [image], buffers: [.buffer(points), .value(pieces.record(at: context.time)), .value(encoding)], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
        let renderer = try Renderer.shared(for: library.device)
        _ = try await renderer.run([placement], bundle: EffectLibrary.bundle)
        let draws = (0..<count).map { index in unsafe UnsafeRawPointer(points.contents()).load(fromByteOffset: index * MemoryLayout<SIMD4<Float>>.stride, as: SIMD4<Float>.self) }.filter { $0.x >= 0 }
        try RenderingError.require(!draws.isEmpty, .parameters)
        let mesh = triangulate(draws)
        let constants: FunctionConstants = [0: .bool(!library.device.supports32BitFloatFiltering)]
        let formats = [pixelFormat, Prepared.workingFormat]
        let pipeline = try await library.renderPipeline(
            vertexFunction: "transition_shard_vertex", fragmentFunction: "transition_shard_fragment", colorPixelFormats: formats, blendModes: [.disabled, .premultipliedAlpha], writeMasks: [[], .all],
            functionConstants: constants)
        let resolvePipeline = try await library.renderPipeline(
            vertexFunction: "transition_shard_resolve_vertex", fragmentFunction: "transition_shard_resolve", colorPixelFormats: formats, writeMasks: [.all, []], functionConstants: constants)
        let buffer = try library.device.buffer(copying: mesh.span)
        return Prepared(settings: self, pipeline: pipeline, resolvePipeline: resolvePipeline, pixelFormat: pixelFormat, vertices: buffer, vertexCount: mesh.count)
    }

    private func triangulate(_ draws: [SIMD4<Float>]) -> [TransitionShard] {
        let center = SIMD2(Double(transitionProgress(impact.x)), Double(transitionProgress(impact.y)))
        let sites = draws.map { point in
            let ray = SIMD2(Double(point.x), Double(point.y)) - center
            let magnitude = hypot(ray.x, ray.y)
            return center + ray * (1 - concentration * (1 - min(1, magnitude)))
        }
        let boundary: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        return sites.enumerated().flatMap { index, site in
            let polygon = sites.enumerated().reduce(boundary) { held, candidate in candidate.offset == index ? held : Self.clip(held, on: site, awayFrom: candidate.element) }
            let travel = site - center
            let distance = hypot(travel.x, travel.y)
            let velocity = SIMD2<Float>(travel / max(0.025, distance) * (0.48 + 0.78 * Double(draws[index].z))) + SIMD2<Float>(0, -0.56)
            let spin = 2 * draws[index].w - 1
            let delay = Float(min(0.55, distance * 0.40 + 0.04 * Double(draws[index].w)))
            return zip(polygon, polygon.dropFirst() + polygon.prefix(1)).flatMap { opening, edge in
                [site, opening, edge].map { point in
                    TransitionShard(pivot: SIMD2<Float>(site), point: SIMD2<Float>(point), edge: SIMD2<Float>(edge), velocity: velocity, spin: spin, delay: delay, opening: SIMD2<Float>(opening))
                }
            }
        }
    }

    private static func clip(_ vertices: [SIMD2<Double>], on site: SIMD2<Double>, awayFrom neighbor: SIMD2<Double>) -> [SIMD2<Double>] {
        let normal = neighbor - site
        let center = (site + neighbor) / 2
        return zip(vertices, vertices.dropFirst() + vertices.prefix(1)).flatMap { start, end -> [SIMD2<Double>] in
            let a = (start.x - center.x) * normal.x + (start.y - center.y) * normal.y
            let b = (end.x - center.x) * normal.x + (end.y - center.y) * normal.y
            let crossing = (a <= 0) != (b <= 0) ? start + (end - start) * (a / (a - b)) : nil
            return [crossing, b <= 0 ? end : nil].compactMap(\.self)
        }
    }
}
