public import CoreGraphics
internal import Encoding
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ShardTransition: Equatable, Sendable {
    public let count: Int
    public let impact: UnitPoint
    public let spin: Angle
    public let gravity: CGFloat
    public let spread: CGFloat
    public let edge: Color
    public let seed: UInt32

    public init(count: Int = 48, impact: UnitPoint = .center, spin: Angle = .degrees(105), gravity: CGFloat = 360, spread: CGFloat = 170, edge: Color = .white.opacity(0.4), seed: UInt32 = 1) {
        self.count = min(max(2, count), 256)
        self.impact = impact
        self.spin = spin
        self.gravity = gravity
        self.spread = spread
        self.edge = edge
        self.seed = seed
    }

    public struct Prepared: Sendable {
        fileprivate static let workingFormat = MTLPixelFormat.rgba32Float
        fileprivate let settings: ShardTransition
        fileprivate let pipeline: any MTLRenderPipelineState
        fileprivate let resolvePipeline: any MTLRenderPipelineState
        fileprivate let pixelFormat: MTLPixelFormat
        fileprivate let vertices: any MTLBuffer
        fileprivate let vertexCount: Int

        internal func encode(
            from source: any MTLTexture, to destination: (any MTLTexture)?, progress: Float, into output: any MTLTexture, pixelFormats: SIMD4<UInt8>, context: EffectContext, graph: inout PassGraph
        ) throws(MetalPipelineError) {
            let textures = [source, destination].compactMap(\.self)
            let device = graph.commandQueue.device
            let invalid = textures.first { input in
                input.device !== device || StorageIdentity.overlaps(input, output) || input.textureType != .type2D || input.isFramebufferOnly || input.storageMode == .memoryless
                    || (!input.usage.isEmpty && !input.usage.contains(.shaderRead))
            }
            switch (output.textureType, output.pixelFormat, invalid) {
            case (.type2D, pixelFormat, nil)
            where output.sampleCount == 1 && output.device === device && vertices.device === device && output.storageMode != .memoryless
                && (output.usage.isEmpty || output.usage.contains(.renderTarget)):
                break
            default: throw .init(subject: "ShardTransition", reason: .invalidPassUsage("Expected matching shard pipeline, distinct image inputs, and a 2D render target on the graph device"))
            }
            let uniforms = PairedTransitionUniforms(
                progress: progress, parameters: SIMD4(Float(settings.spin.radians), Float(max(0, settings.gravity)), Float(max(0, settings.spread)), 0),
                fromRect: SIMD4(Float(output.width), Float(output.height), 0, 0), tint: context.resolveLinearSRGB(settings.edge), pixelFormats: pixelFormats)
            let scratch = try graph.scratch.allocate(uniforms)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.workingFormat, width: output.width, height: output.height, mipmapped: false)
            descriptor.storageMode = .memoryless
            descriptor.usage = .renderTarget
            let working: any MTLTexture =
                switch device.makeTexture(descriptor: descriptor) {
                case let texture?: texture
                case nil: throw .init(subject: "ShardTransition", reason: .resourceCreationFailed("Linear shard attachment"))
                }
            let moving = progress > 0 && progress < 1
            let endpoint: (any MTLTexture)? = moving ? nil : progress <= 0 ? source : destination
            let rasterTable: (any MTL4ArgumentTable)? = moving ? try graph.argumentTable(buffers: [scratch.binding, .buffer(vertices, offset: 0)], textures: [source, destination]) : nil
            let resolveTable = try graph.argumentTable(buffers: [scratch.binding], textures: [endpoint])
            let pass = MTL4RenderPassDescriptor()
            pass.colorAttachments[0].texture = output
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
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

    @concurrent public func prepare(in library: PipelineLibrary, pixelFormat: MTLPixelFormat) async throws(MetalPipelineError) -> Prepared {
        let mesh = triangulate()
        let constants: FunctionConstants = [0: .bool(!library.device.supports32BitFloatFiltering)]
        let formats = [pixelFormat, Prepared.workingFormat]
        let pipeline = try await library.renderPipeline(
            vertexFunction: "transition_shard_vertex", fragmentFunction: "transition_shard_fragment", colorPixelFormats: formats, blendModes: [.disabled, .premultipliedAlpha], writeMasks: [[], .all],
            functionConstants: constants)
        let resolvePipeline = try await library.renderPipeline(
            vertexFunction: "transition_shard_resolve_vertex", fragmentFunction: "transition_shard_resolve", colorPixelFormats: formats, writeMasks: [.all, []], functionConstants: constants)
        let buffer = mesh.withUnsafeBytes { bytes in unsafe bytes.baseAddress.flatMap { address in unsafe library.device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared) }
        }
        return switch buffer {
        case .some(let buffer): Prepared(settings: self, pipeline: pipeline, resolvePipeline: resolvePipeline, pixelFormat: pixelFormat, vertices: buffer, vertexCount: mesh.count)
        case nil: throw .init(subject: "ShardTransition", reason: .resourceCreationFailed("Shard triangle mesh"))
        }
    }

    private func triangulate() -> [TransitionShard] {
        let center = SIMD2(Double(transitionProgress(impact.x)), Double(transitionProgress(impact.y)))
        let side = Int(ceil(sqrt(Double(count))))
        let random = { (cell: Int, lane: UInt64) -> Double in
            let first = (UInt64(cell) ^ (UInt64(seed) << 32) ^ lane) &* 0x9E3779B97F4A7C15
            let mixed = ((first ^ (first >> 30)) &* 0xBF58476D1CE4E5B9)
            let last = ((mixed ^ (mixed >> 27)) &* 0x94D049BB133111EB)
            return Double((last ^ (last >> 31)) >> 11) * 0x1p-53
        }
        let sites = (0..<count).map { index in
            let raw = (SIMD2(Double(index % side), Double(index / side)) + SIMD2(random(index, 1), random(index, 2)) * 0.75 + 0.125) / Double(side)
            let ray = raw - center
            let magnitude = hypot(ray.x, ray.y)
            return center + ray * (0.42 + 0.58 * min(1, magnitude))
        }
        let boundary: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        return sites.enumerated().flatMap { index, site in
            let polygon = sites.enumerated().reduce(boundary) { held, candidate in candidate.offset == index ? held : Self.clip(held, on: site, awayFrom: candidate.element) }
            let travel = site - center
            let distance = hypot(travel.x, travel.y)
            let velocity = SIMD2<Float>(travel / max(0.025, distance) * (0.48 + 0.78 * random(index, 3))) + SIMD2<Float>(0, -0.56)
            let spin = Float(2 * random(index, 4) - 1)
            let delay = Float(min(0.55, distance * 0.40 + 0.04 * random(index, 5)))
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
