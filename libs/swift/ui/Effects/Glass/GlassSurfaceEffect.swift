internal import Algorithms
internal import Interface
public import CoreGraphics
public import Rendering
@unsafe @preconcurrency public import Metal
internal import EffectsLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum GlassEffect: InlineSurfaceEffect, ComputeEffect {
    public enum Material: UInt32, CaseIterable, Sendable { case bk7, crown, flint, diamond, water }

    /// The material supplies the reference refractive index unless `refractiveIndex` overrides it.
    case clearGlass(
        cornerRadii: SIMD4<Float>? = nil, continuousCorners: Bool = true, tint: Color? = nil, tintOpacity: CGFloat = 0.08, rimColor: Color? = nil, rimOpacity: CGFloat = 0.32, feather: CGFloat = 1.5,
        bend: CGFloat = 0.12, dispersion: CGFloat = 2.5, frost: CGFloat = 0.8, rimWidth: CGFloat = 1.25, refractiveIndex: CGFloat? = nil, specularStrength: CGFloat = 0.24, material: Material = .bk7)
    /// The material supplies the reference refractive index unless `refractiveIndex` overrides it.
    case liquidLens(
        cornerRadius: CGFloat? = nil, thickness: CGFloat = 14, refractiveIndex: CGFloat? = nil, dispersion: CGFloat = 1.2, fresnelStrength: CGFloat = 0.65, bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22, tint: Color? = nil, tintOpacity: CGFloat = 0.06, rimColor: Color? = nil, rimOpacity: CGFloat = 0.45, continuousCorners: Bool = true, material: Material = .bk7)
    case enclosureBevel(
        cornerRadius: CGFloat = 18, bevelWidth: CGFloat = 2.5, keyStrength: CGFloat = 0.8, fillStrength: CGFloat = 0.35, tint: Color? = nil, tintOpacity: CGFloat = 0.06, highlightColor: Color? = nil)
    case reliefSurface(depth: CGFloat = 4, smoothness: CGFloat = 1.5, lightAngle: Angle = .degrees(-45), highlightColor: Color? = nil, highlightOpacity: CGFloat = 0.4)

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .clearGlass(_, _, let tint, _, let rim, _, _, _, _, _, _, _, _, _), .liquidLens(_, _, _, _, _, _, _, let tint, _, let rim, _, _, _): [tint, rim]
            case .enclosureBevel(_, _, _, _, let tint, _, let highlight): [tint, highlight]
            case .reliefSurface(_, _, _, let highlight, _): [highlight]
            }
        return Set(colors.compactMap(\.self))
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .clearGlass, .liquidLens: true
        case .enclosureBevel, .reliefSurface: false
        }
    }

    public var drivers: EffectDriver {
        switch self {
        case .liquidLens: .hover
        case .clearGlass, .enclosureBevel, .reliefSurface: []
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        switch self {
        case .clearGlass(_, _, _, _, _, _, _, _, _, _, _, _, _, let material):
            let uniforms = makeClearGlassUniforms(size: size, context: context, budget: budget)
            let frostReach = uniforms.frost > 0 ? 0.5 + 0.75 * uniforms.frost : 0
            let pad = CGFloat(abs(uniforms.bend) * Float(max(size.width, size.height)) * 0.5 + abs(uniforms.dispersion) + frostReach)
            return .layer(EffectShaderID.clearGlassSurface.shader(uniforms, material: material), maxSampleOffset: CGSize(width: pad, height: pad))
        case .liquidLens(_, _, _, _, _, _, _, _, _, _, _, _, let material):
            let uniforms = makeLiquidLensUniforms(size: size, context: context, budget: budget)
            let reach = CGFloat(uniforms.thickness)
            let sampleOffset = CGSize(width: min(reach, max(0, size.width)), height: min(reach, max(0, size.height)))
            return .layer(EffectShaderID.liquidLensSurface.shader(uniforms, material: material), maxSampleOffset: sampleOffset)
        case .enclosureBevel(let cornerRadius, let bevelWidth, let keyStrength, let fillStrength, let tint, let tintOpacity, let highlightColor):
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), secondary: context.resolveColor(highlightColor, fallback: \.primaryInk),
                params0: SIMD4(Float(max(0, cornerRadius)), Float(max(1, bevelWidth)), Float(max(0, keyStrength)), Float(max(0, fillStrength))))
            return .layer(EffectShaderID.glassEnclosureBevel.shader(uniforms), maxSampleOffset: CGSize(width: 2, height: 2))
        case .reliefSurface(let depth, let smoothness, let lightAngle, let highlightColor, let highlightOpacity):
            let clampedDepth = Float(min(max(depth, 0), 12)) * Float(budget.sampleScale)
            let clampedSmooth = Float(min(max(smoothness, 0.5), 4.0))
            let uniforms = EffectUniforms.make(
                primary: context.resolveColor(highlightColor, fallback: \.primaryInk, opacity: min(max(highlightOpacity, 0), 1)),
                params0: SIMD4(clampedDepth, clampedSmooth, Float(lightAngle.radians), 0))
            let pad = CGFloat(clampedDepth + clampedSmooth)
            return .layer(EffectShaderID.glassReliefSurface.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
        }
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(source.device === destination.device && source.device === graph.commandQueue.device, .sameDevice)
        _ = try [source, destination].map { texture throws(RenderingError) in
            try RenderingError.require(texture.textureType == .type2D, .textureType(texture.textureType))
            try RenderingError.require(texture.storageMode != .memoryless, .storageMode(texture.storageMode))
            try RenderingError.require(!texture.isFramebufferOnly, .framebufferAccess)
        }
        try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)
        try RenderingError.require(!StorageIdentity.overlaps(source, destination), .disjointStorage)
        let size = CGSize(width: destination.width, height: destination.height)
        switch self {
        case .clearGlass(_, _, _, _, _, _, _, _, _, _, _, _, _, let material):
            let uniforms = makeClearGlassUniforms(size: size, context: context, budget: budget, colorSpace: context.destination)
            let backdrop = try frostBackdrop(source: source, radius: uniforms.frost, into: &graph)
            let constants: FunctionConstants = [
                0: .uint32(material.rawValue), 1: .bool(uniforms.bend != 0 || uniforms.dispersion != 0), 2: .bool(uniforms.dispersion != 0), 3: .bool(uniforms.frost > 0),
                4: .bool(uniforms.tintColor.w > 0), 5: .bool(uniforms.rimColor.w > 0 && uniforms.rimWidth > 0), 6: .bool(uniforms.specularStrength > 0)
            ]
            try EffectLibrary.dispatchCompute(label: "Effects.ClearGlassSurface", uniforms: uniforms, steps: [("clear_glass_effect", backdrop, destination)], into: &graph, constants: constants)
        case .liquidLens(_, _, _, _, _, _, _, _, _, _, _, _, let material):
            let uniforms = makeLiquidLensUniforms(size: size, context: context, budget: budget, colorSpace: context.destination, samplesPerPoint: Float(1 / context.pixelLength))
            let constants: FunctionConstants = [
                0: .uint32(material.rawValue), 1: .bool(uniforms.thickness > 0), 2: .bool(uniforms.dispersion > 0), 4: .bool(uniforms.tintColor.w > 0),
                5: .bool(uniforms.rimColor.w > 0 && uniforms.fresnelStrength > 0), 6: .bool(uniforms.fresnelStrength > 0)
            ]
            try EffectLibrary.dispatchCompute(label: "Effects.PhysicalLiquidLens", uniforms: uniforms, steps: [("liquid_lens_effect", source, destination)], into: &graph, constants: constants)
        case .enclosureBevel, .reliefSurface: throw .init(.unmet(.effectCase))
        }
    }

    private func frostBackdrop(source: any MTLTexture, radius: Float, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let availableLevels = Int.bitWidth - max(source.width, source.height).leadingZeroBitCount
        let levelCount = 1 + Int(min(Float(availableLevels - 1), ceil(log2(max(radius, 1)))))
        switch levelCount {
        case ...1: return source
        default:
            let device = source.device
            let label = "Effects.GlassFrost"
            let (pyramid, views) = try ComputeEffectSession(device: device).pyramid(
                of: Self.self, width: source.width, height: source.height, pixelFormat: source.pixelFormat, levels: levelCount, in: &graph)
            let uniforms = BlurUniforms(direction: .zero, radius: 1, sigma: 0, tapCount: 0, flags: .noKaris)
            let constants = try graph.scratch.allocate(uniforms)
            let pipeline = try EffectLibrary.computePipeline("blur_kawase_downsample", device: device)
            let base = views[0]
            let copy = [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: base, access: .write(stages: .blit))]
            let reductions = try views.adjacentPairs().map { input, output throws(RenderingError) in
                let table = try graph.argumentTable(buffers: [.buffer(constants.buffer, offset: constants.offset)], textures: [output, input])
                let grid = MTLSize(width: output.width, height: output.height, depth: 1)
                let group = try Renderer.threadgroupSize(for: .threads(grid), pipeline: pipeline)
                let usages = [
                    PassResourceUsage(resource: input, access: .read(stages: .dispatch)), PassResourceUsage(resource: output, access: .write(stages: .dispatch)),
                    PassResourceUsage(resource: constants.buffer, access: .read(stages: .dispatch))
                ]
                return (table: table, grid: grid, group: group, usages: usages)
            }
            try graph.computePass(label: label, usages: copy + reductions.flatMap(\.usages)) { scope in
                scope.encode(accessing: copy) { command in
                    command.encoder.copy(sourceTexture: source, sourceSlice: 0, sourceLevel: 0, destinationTexture: base, destinationSlice: 0, destinationLevel: 0, sliceCount: 1, levelCount: 1)
                }
                scope.setComputePipelineState(pipeline)
                reductions.forEach { reduction in
                    scope.encode(accessing: reduction.usages) { command in
                        command.setArgumentTable(reduction.table)
                        command.dispatchThreads(reduction.grid, threadsPerThreadgroup: reduction.group)
                    }
                }
            }
            return pyramid
        }
    }

    internal func makeClearGlassUniforms(size: CGSize, context: EffectContext, budget: EffectBudget, colorSpace: PixelColorSpace = .extendedLinearDisplayP3) -> ClearGlassUniforms {
        switch self {
        case .clearGlass(
            let cornerRadii, let continuousCorners, let tint, let tintOpacity, let rimColor, let rimOpacity, let feather, let bend, let dispersion, let frost, let rimWidth, let refractiveIndex,
            let specularStrength, _):
            let scale = Float(budget.sampleScale)
            let bounds = SIMD4<Float>(0, 0, Float(size.width), Float(size.height))
            let effectiveRadii = cornerRadii ?? SIMD4<Float>(repeating: context.theme.cornerRadius)
            let tintRGBA = context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1))
            let rimRGBA = context.resolveColor(rimColor, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))
            let frostAmount: Float = context.reduceTransparency ? 0 : Float(max(0, frost)) * scale
            let glassFlags: ClearGlassFlags = continuousCorners ? .continuous : []
            return ClearGlassUniforms(
                bounds: bounds, cornerRadii: effectiveRadii, tintColor: EffectContext.convertLinearDisplayP3(tintRGBA, to: colorSpace),
                rimColor: EffectContext.convertLinearDisplayP3(rimRGBA, to: colorSpace), feather: Float(max(0.5, feather)), bend: Float(bend) * scale, dispersion: Float(dispersion) * scale,
                frost: frostAmount, rimWidth: Float(max(0, rimWidth)), refractiveIndex: Self.indexOverride(refractiveIndex), flags: glassFlags, specularStrength: Float(max(0, specularStrength)))
        default: return ClearGlassUniforms()
        }
    }

    internal func makeLiquidLensUniforms(
        size: CGSize, context: EffectContext, budget: EffectBudget, colorSpace: PixelColorSpace = .extendedLinearDisplayP3, samplesPerPoint: Float = 1
    ) -> LiquidLensUniforms {
        switch self {
        case .liquidLens(
            let cornerRadius, let thickness, let refractiveIndex, let dispersion, let fresnelStrength, let bandAngle, let bandWidth, let tint, let tintOpacity, let rimColor, let rimOpacity,
            let continuousCorners, _):
            let halfW = Float(size.width) * 0.5
            let halfH = Float(size.height) * 0.5
            let interaction = context.interaction
            let centerX = interaction.isActive ? Float(interaction.normalizedLocation.x) * Float(size.width) : halfW
            let centerY = interaction.isActive ? Float(interaction.normalizedLocation.y) * Float(size.height) : halfH
            let scale = Float(budget.sampleScale)
            let tintRGBA = context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1))
            let rimRGBA = context.resolveColor(rimColor, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))
            let boundsVec = SIMD4<Float>(0, 0, Float(size.width), Float(size.height))
            let centerVec = SIMD2<Float>(centerX, centerY)
            let extentVec = SIMD2<Float>(halfW, halfH)
            let radiusValue = max(0, cornerRadius.map(Float.init) ?? context.theme.cornerRadius) * samplesPerPoint
            let sampleThickness = Float(thickness) * samplesPerPoint * scale
            let thicknessValue = sampleThickness.isFinite ? max(0, sampleThickness) : 0
            let dispersionValue = Float(max(0, dispersion)) * scale
            let fresnelValue = Float(max(0, fresnelStrength))
            let bandAngleValue = Float(bandAngle.radians)
            let bandWidthValue = Float(max(0.02, bandWidth))
            return LiquidLensUniforms(
                bounds: boundsVec, tintColor: EffectContext.convertLinearDisplayP3(tintRGBA, to: colorSpace), rimColor: EffectContext.convertLinearDisplayP3(rimRGBA, to: colorSpace),
                center: centerVec, extent: extentVec, cornerRadius: radiusValue, thickness: thicknessValue, refractiveIndex: Self.indexOverride(refractiveIndex), dispersion: dispersionValue,
                fresnelStrength: fresnelValue, bandAngle: bandAngleValue, bandWidth: bandWidthValue, flags: continuousCorners ? .continuous : [])
        default: return LiquidLensUniforms()
        }
    }

    private static func indexOverride(_ value: CGFloat?) -> Float { value.map(Float.init).flatMap { $0.isFinite ? max(1, $0) : nil } ?? 0 }
}
