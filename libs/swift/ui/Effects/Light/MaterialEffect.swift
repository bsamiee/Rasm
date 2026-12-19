public import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
public import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct MaterialEffect: DrawnEffect {
    public var pattern: Pattern
    public var lighting: MaterialLighting
    public var origin: SIMD3<Float>
    public var metersPerPoint: Float
    public var projection: simd_quatf
    public var projectedScale: Float
    public var reliefStrength: Float
    public var opacity: Float
    public var seed: UInt32

    public init(
        pattern: Pattern, lighting: MaterialLighting = .init(), origin: SIMD3<Float> = .zero, metersPerPoint: Float = 0.001, opacity: Float = 1, seed: UInt32 = 0, projectedScale: Float = 1,
        reliefStrength: Float = 1, projection: simd_quatf = simd_quatf()
    ) {
        self.pattern = pattern
        self.lighting = lighting
        self.origin = origin
        self.metersPerPoint = metersPerPoint
        self.projection = projection
        self.projectedScale = projectedScale
        self.reliefStrength = reliefStrength
        self.opacity = opacity
        self.seed = seed
    }

    // --- [ROUTES]

    public var drivers: EffectDriver {
        switch pattern {
        case .liquidMetal(let speed, _, _, _, _, _): speed == 0 ? [] : .clock
        case .paper, .timber, .stone, .concrete, .masonry, .fabric, .metalFlake, .ceramic, .terrazzo, .machined, .lit, .thinFilm: []
        }
    }

    public var authoredColors: Set<Color> { pattern.shader.colors.union(lighting.lights.prefix(MaterialLighting.lightCapacity).map(\.color)).union([lighting.sky, lighting.horizon, lighting.strip]) }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { material(scale: metersPerPoint, illuminated: true, hasSource: true, context: context) }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(.layered(source), to: destination, context: context, into: &graph) }

    public func encode(
        to output: any MTLTexture, into graph: inout PassGraph, positions: (any MTLTexture)? = nil, charts: (any MTLTexture)? = nil, source: (any MTLTexture)? = nil, channels: MaterialChannels = .lit,
        context: EffectContext = .idle
    ) throws(RenderingError) {
        try RenderingError.require(source != nil || !pattern.requiresSource(allowsDefaultBase: true), .requiredInput)
        try RenderingError.require(channels.supports(output.pixelFormat), .pixelFormat(output.pixelFormat))
        let device = graph.commandQueue.device
        try charts?.validateField(inputs: [], device: device, formats: [.r32Uint])
        try source?.validateField(inputs: [], device: device, formats: MTLPixelFormat.floatRGBA)
        let placement: Placement =
            switch (positions, charts) {
            case (let positions?, let charts): .projected(positions, charts: charts, source: source)
            case (nil, nil): .planar(source)
            case (nil, .some): throw .init(.unmet(.requiredInput))
            }
        try encode(placement, to: output, context: context, into: &graph, channels: channels)
    }

    public func bake(
        metersPerTexel: Float, into targets: (base: any MTLTexture, properties: any MTLTexture, direction: any MTLTexture, features: any MTLTexture), source: (any MTLTexture)? = nil,
        projection: (positions: any MTLTexture, charts: (any MTLTexture)?)? = nil, coating: (any MTLTexture)? = nil, context: EffectContext = .idle
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(source != nil || !pattern.requiresBakeSource, .requiredInput)
        try RenderingError.require(projection != nil || metersPerTexel.isFinite && metersPerTexel > 0, .parameters)
        let fields = [targets.base, targets.properties, targets.direction, targets.features]
        let outputs = fields + [coating].compactMap(\.self)
        let inputs: [(texture: (any MTLTexture)?, formats: [MTLPixelFormat])] = [(projection?.positions, [.rgba32Float]), (projection?.charts, [.r32Uint]), (source, MTLPixelFormat.floatRGBA)]
        let textures = inputs.map(\.texture)
        let reads = textures.compactMap(\.self)
        let bindings = outputs.map { (texture: Optional.some($0), formats: MTLPixelFormat.floatRGBA) } + inputs
        try RenderingError.require(outputs.allSatisfy { ($0.width, $0.height) == (targets.base.width, targets.base.height) }, .matchingExtent)
        try PassResourceUsage.validateTextureBindings(outputs.map { .init(resource: $0, access: .write(stages: .dispatch)) })
        switch bindings.first(where: { entry in entry.texture.map { !entry.formats.contains($0.pixelFormat) } ?? false })?.texture {
        case let texture?: throw .init(.unmet(.pixelFormat(texture.pixelFormat)))
        case nil: ()
        }
        _ = try outputs.map { texture throws(RenderingError) in try texture.validateWrite(inputs: reads, device: targets.base.device) }
        let material = material(scale: metersPerTexel, illuminated: false, hasSource: source != nil, context: context)
        return Pass(
            "bake_\(material.function.name)", bindings: Pass.bindings(fields.map(Optional.some) + textures + [coating], buffers: [.bytes(Array(material.record), accesses: [])]), library: .rendering)
    }

    public func encode(
        base: any MTLTexture, geometry: any MTLTexture, geometryKind: Geometry, to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle,
        sourceColorSpace: PixelColorSpace? = nil
    ) throws(RenderingError) {
        try output.validateWrite(inputs: [base, geometry], device: graph.commandQueue.device)
        let (height, normals): (Float, UInt32) =
            switch geometryKind {
            case .height(let scale): (scale, 0)
            case .normal: (0, 1)
            }
        let finish = finish(scale: metersPerPoint * Float(context.pixelLength), context: context)
        let record = ReliefMapRecord(
            finish: finish.record, height: height, normals: normals, source: (sourceColorSpace ?? context.destination).stored(in: base.pixelFormat).displayEncoding,
            destination: context.destination.stored(in: output.pixelFormat).displayEncoding)
        let pass = EffectLibrary.pass("relief_map", textures: [output, base, geometry], buffers: [.value(record), finish.lights.isEmpty ? .value(FinishLightRecord()) : .bytes(Array(finish.lights))])
        try EffectLibrary.encode([pass], into: &graph)
    }

    // --- [RECORDS]

    private enum Placement {
        case planar((any MTLTexture)?)
        case projected(any MTLTexture, charts: (any MTLTexture)?, source: (any MTLTexture)?)
        case layered(any MTLTexture)
    }

    private func encode(_ placement: Placement, to output: any MTLTexture, context: EffectContext, into graph: inout PassGraph, channels: MaterialChannels = .lit) throws(RenderingError) {
        let device = graph.commandQueue.device
        let (prefix, source, geometry): (String, (any MTLTexture)?, [(any MTLTexture)?]) =
            switch placement {
            case .planar(let source): ("planar", source, [])
            case .projected(let positions, let charts, let source): ("projected", source, [positions, charts])
            case .layered(let source): ("layered", source, [])
            }
        let textures = [source] + geometry
        try output.validateWrite(inputs: textures.compactMap(\.self), device: device)
        let material = material(scale: metersPerPoint, illuminated: channels == .lit, hasSource: source != nil, context: context)
        let buffers: [Pass.Argument] = [.value(EffectFrameRecord(context, in: output.pixelFormat, size: material.record.count)), .bytes(Array(material.record), accesses: [])]
        let tiles = Pass.Grid.threads(MTLSize(width: output.width, height: output.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        let pass = EffectLibrary.pass("\(prefix)_\(material.function.name)", textures: [output] + textures, buffers: buffers, constants: [0: .uint32(channels.rawValue)], grid: tiles)
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.\(material.function.name)")
    }

    private func material(scale: Float, illuminated: Bool, hasSource: Bool, context: EffectContext) -> EffectDraw {
        let (record, lights) = finish(scale: scale, context: context, illuminated: illuminated)
        return pattern.shader.draw(record, lights, hasSource, context)
    }

    private func finish(scale: Float, context: EffectContext, illuminated: Bool = true) -> (record: SurfaceFinishRecord, lights: Data) {
        let lights = illuminated ? lighting.lights(in: context) : []
        let record = lighting.record(
            film: pattern.film, origin: origin, scale: scale, opacity: opacity, seed: seed, reliefStrength: reliefStrength, projectedScale: projectedScale, projection: projection.vector,
            lightCount: UInt32(lights.count), illuminated: illuminated, context: context)
        return (record, Data(elements: lights))
    }
}

extension MaterialChannels {
    fileprivate func supports(_ format: MTLPixelFormat) -> Bool {
        switch self {
        case .lit, .base: true
        case .properties: MTLPixelFormat.floatRGBA.contains(format)
        case .normal: format.storesSignedNormal
        }
    }
}

extension MTLPixelFormat {
    internal static let floatRGBA: [Self] = [.rgba16Float, .rgba32Float]

    internal var storesSignedNormal: Bool { self == .rgba8Snorm || self == .rgba16Snorm || Self.floatRGBA.contains(self) }
}
