internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum SurfaceBlurKernel: String {
    case copy = "blur_surface_copy"
    case field = "blur_surface_field"
    case squircle = "blur_surface_squircle"
    case backdrop = "blur_surface_backdrop"
    case directional = "blur_surface_directional"
    case spectral = "blur_surface_spectral"
    case gaussian = "blur_surface_gaussian"
    case karis = "blur_surface_karis"
    case downsample = "blur_surface_downsample"
    case upsample = "blur_surface_upsample"

    var usesSourcePyramid: Bool {
        switch self {
        case .field, .squircle, .backdrop: true
        default: false
        }
    }
}

private enum SurfaceBlurPasses {
    case sample(SurfaceBlurKernel)
    case gaussian(BlurEffect.GaussianAxis)
    case kawase(Int, karis: Bool)
}

// --- [MODELS] --------------------------------------------------------------------------

private struct SurfaceBlurRecipe {
    let passes: SurfaceBlurPasses
    var parameters: SIMD4<Float> = .zero
    var geometry: SIMD4<Float> = .zero
    var coverage: SIMD4<Float> = .zero
    var tint: SIMD4<Float> = .zero
    var edge: BlurEffect.SourceEdge = .transparent
    var mode: UInt32 = 0
    var taps: Int = 1

    var isCopy: Bool {
        switch passes {
        case .sample(.copy): true
        default: false
        }
    }

    func sourceSupport(sampleLength: Float) -> Double {
        switch passes {
        case .sample(let kernel) where kernel.usesSourcePyramid: Double(parameters.x) / (Double(sampleLength) * Double(taps).squareRoot())
        default: 0
        }
    }
}

private struct SurfaceBlurStage {
    let kernel: SurfaceBlurKernel
    let parameters: SIMD4<Float>
    var mode: UInt32 = 0
}

extension BlurEffect {
    public struct PreparedSource: Sendable {
        public let revision: UInt64
        fileprivate let texture: any MTLTexture
        fileprivate let colorSpace: PixelColorSpace
    }

    public static func prepareSource(
        _ source: any MTLTexture, colorSpace: PixelColorSpace, revision: UInt64, using ring: FrameRing, pixelExtent: CGRect? = nil, after producers: [GPUSubmission] = []
    ) async throws(MetalPipelineError) -> PreparedSource {
        let crop = try source.blurCrop(pixelExtent, device: ring.device)
        let encoding = UInt32(colorSpace.textureEncoding(source.pixelFormat))
        let levels = Self.levelCount(width: Int(crop.z), height: Int(crop.w))
        let session = ComputeEffectSession(device: ring.device)
        let pyramid = try session.makeTexture(width: Int(crop.z), height: Int(crop.w), pixelFormat: source.pixelFormat.blurIntermediate, label: "Effects.Blur.Source", levels: levels)
        let submission = try await ring.submit(label: "Effects.Blur.Prepare", after: producers) { graph throws(MetalPipelineError) in
            let views = try (0..<levels).map { level throws(MetalPipelineError) in
                switch pyramid.makeTextureView(pixelFormat: pyramid.pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1) {
                case let view?: view
                case nil: throw .init(subject: "Effects.Blur.Source", reason: .resourceCreationFailed("Mip level \(level)"))
                }
            }
            graph.residency.retain(pyramid)
            let passes = try Self.sourcePasses(source: source, crop: crop, encoding: encoding, levels: views, into: &graph)
            try ProceduralDispatch.encode(passes, into: &graph)
        }
        _ = try await submission.completion()
        let workingSpace: PixelColorSpace = encoding == 1 || encoding == 2 ? .extendedLinearDisplayP3 : .extendedLinearSRGB
        return PreparedSource(revision: revision, texture: pyramid, colorSpace: workingSpace)
    }

    public func encode(
        source: PreparedSource, destination: any MTLTexture, budget: EffectBudget, into graph: inout PassGraph, session: ComputeEffectSession? = nil, context: EffectContext = .idle,
        radiusField: CoverageField.Raster? = nil, applicationMask: CoverageField.Raster? = nil
    ) throws(MetalPipelineError) {
        try encodeSurface(
            source: source.texture, crop: nil, availableLevel: source.texture.mipmapLevelCount - 1, colorSpace: source.colorSpace, destination: destination, session: session, context: context,
            budget: budget, radiusField: radiusField, applicationMask: applicationMask, into: &graph)
    }

    internal func encodeSurface(
        source: any MTLTexture, crop sourcePixelExtent: CGRect?, availableLevel: Int, colorSpace: PixelColorSpace, destination: any MTLTexture, session: ComputeEffectSession?, context: EffectContext,
        budget: EffectBudget, radiusField: CoverageField.Raster?, applicationMask: CoverageField.Raster?, into graph: inout PassGraph
    ) throws(MetalPipelineError) {
        let label = "Effects.SurfaceBlur"
        let device = graph.commandQueue.device
        let session = session ?? ComputeEffectSession(device: device)
        let crop = try source.blurCrop(sourcePixelExtent, device: device)
        let recipe = try surfaceRecipe(context: context, budget: budget, raster: radiusField)
        let radiusField = recipe.isCopy ? nil : radiusField
        let applicationMask = recipe.isCopy ? nil : applicationMask
        try destination.validateField(inputs: [source] + [radiusField, applicationMask].compactMap { $0?.texture }, device: device, matchingSize: false)
        try PassGraph.require(
            session.device === device && destination.pixelFormat.isBlurColor && (destination.usage.isEmpty || destination.usage.contains(.shaderWrite)) && !destination.isFramebufferOnly
                && destination.storageMode != .memoryless, subject: label, message: "Blur requires a shader-writable color destination and a session on the command-queue device")
        let pixelLength = Float(context.pixelLength)
        let points = SIMD2(Float(destination.width), Float(destination.height)) * pixelLength
        let sampleLengths = points / SIMD2(Float(crop.z), Float(crop.w))
        let sourceSampleLength =
            switch (crop.z, crop.w) {
            case (1, _): sampleLengths.y
            case (_, 1): sampleLengths.x
            default: max(sampleLengths.x, sampleLengths.y)
            }
        try PassGraph.require(
            [points.x, points.y, sourceSampleLength].allSatisfy(\.isFinite)
                && [recipe.parameters, recipe.geometry, recipe.coverage, recipe.tint].allSatisfy { value in value.x.isFinite && value.y.isFinite && value.z.isFinite && value.w.isFinite }
                && pixelLength > 0 && sourceSampleLength > 0, subject: label, message: "Blur controls and texture scale must be finite")
        let radiusFit: CoverageField.ImageFit? =
            switch self {
            case .variableRadius(_, let field, _):
                switch field.source {
                case .image(_, let fit): fit
                default: nil
                }
            default: nil
            }
        let field = try radiusField?.shaderField(fit: radiusFit) ?? BlurImageField()
        let mask = try applicationMask?.shaderField() ?? BlurImageField()
        let sourceEncoding = UInt32(colorSpace.textureEncoding(source.pixelFormat))
        let destinationEncoding = UInt32(context.destination.textureEncoding(destination.pixelFormat))
        let width = Int(crop.z)
        let height = Int(crop.w)
        let fullSource = width == source.width && height == source.height
        let aligned = width == destination.width && height == destination.height
        let targetLevel = min(Int(ceil(log2(max(1, recipe.sourceSupport(sampleLength: sourceSampleLength))))), Self.levelCount(width: width, height: height) - 1)
        let workingEncoding: UInt32 = sourceEncoding == 1 || sourceEncoding == 2 ? 1 : 0
        let format = source.pixelFormat.blurIntermediate
        let (working, preparation): (any MTLTexture, [ProceduralDispatch])
        switch (recipe.passes, fullSource, sourceEncoding, targetLevel) {
        case (.sample(.copy), _, _, _) where aligned: (working, preparation) = (source, [])
        case (_, true, 0...1, _) where targetLevel <= availableLevel: (working, preparation) = (source, [])
        default:
            let pyramid = try session.pyramid(of: SurfaceBlurPasses.self, width: width, height: height, pixelFormat: format, levels: targetLevel + 1, in: &graph)
            working = pyramid.texture
            preparation = try Self.sourcePasses(source: source, crop: crop, encoding: sourceEncoding, levels: pyramid.levels, into: &graph)
        }

        let (stages, intermediates) = try Self.filterStages(recipe, format: format, destination: destination, pixelLength: pixelLength, session: session, into: &graph)
        let alignedCrop = try graph.scratch.allocate(aligned ? crop : .zero).binding
        let sampledCrop = try graph.scratch.allocate(SIMD4<UInt32>.zero).binding
        let path = [working] + intermediates + [destination]
        let filtering = try zip(stages, path.adjacentPairs()).enumerated().map { index, pair throws(MetalPipelineError) in
            let (stage, (input, output)) = pair
            let final = index == stages.count - 1
            let original = final ? (aligned ? source : working) : input
            let uniforms = SurfaceBlurUniforms(
                parameters: stage.parameters, geometry: recipe.geometry, coverage: recipe.coverage, tint: recipe.tint, radiusField: field, applicationMask: final ? mask : BlurImageField(),
                pixelLength: sourceSampleLength, taps: Float(recipe.taps), edge: UInt32(recipe.edge.rawValue), mode: stage.mode, sourceEncoding: final && aligned ? sourceEncoding : workingEncoding,
                destinationEncoding: final ? destinationEncoding : workingEncoding, maxLOD: Float(targetLevel), reserved: 0, extent: points)
            let buffer = try graph.scratch.allocate(uniforms).binding
            return ProceduralDispatch(
                stage.kernel.rawValue, output: output, inputs: [input, radiusField?.texture ?? input, final ? applicationMask?.texture ?? input : input, original],
                buffers: [buffer, final ? alignedCrop : sampledCrop])
        }
        switch format {
        case .rgba32Float where !device.supports32BitFloatFiltering:
            switch preparation.first {
            case .some: try ProceduralDispatch.encode(preparation, into: &graph, label: label)
            case nil: break
            }
            try ProceduralDispatch.encode(filtering, into: &graph, label: label, constants: [0: .bool(true)])
        default: try ProceduralDispatch.encode(preparation + filtering, into: &graph, label: label)
        }
    }

    private static func levelCount(width: Int, height: Int) -> Int { Int.bitWidth - max(width, height).leadingZeroBitCount }

    private static func sourcePasses(
        source: any MTLTexture, crop: SIMD4<UInt32>, encoding: UInt32, levels: [any MTLTexture], into graph: inout PassGraph
    ) throws(MetalPipelineError) -> [ProceduralDispatch] {
        let transfer = try graph.scratch.allocate(SIMD4(crop.x, crop.y, encoding, 0)).binding
        let prepare = ProceduralDispatch("blur_import_source", output: levels[0], inputs: [source], buffers: [transfer])
        let reduce = try graph.scratch.allocate(PlatformImagePass.PyramidReduction.average.rawValue).binding
        return [prepare] + levels.adjacentPairs().map { upper, lower in ProceduralDispatch("image_pyramid", output: lower, inputs: [upper], buffers: [reduce]) }
    }

    private static func filterStages(
        _ recipe: SurfaceBlurRecipe, format: MTLPixelFormat, destination: any MTLTexture, pixelLength: Float, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(MetalPipelineError) -> ([SurfaceBlurStage], [any MTLTexture]) {
        let width = destination.width
        let height = destination.height
        switch recipe.passes {
        case .sample(let kernel): return ([SurfaceBlurStage(kernel: kernel, parameters: recipe.parameters, mode: recipe.mode)], [])
        case .gaussian(let axis):
            let stages = axis.spatialOrder.map { axis in
                SurfaceBlurStage(kernel: .gaussian, parameters: SIMD4(recipe.parameters.x, Float(axis.direction.x), Float(axis.direction.y), recipe.parameters.w))
            }
            let intermediates: [any MTLTexture] = stages.count > 1 ? [try session.makeTexture(width: width, height: height, pixelFormat: format, label: "Effects.GaussianBlur.Intermediate")] : []
            return (stages, intermediates)
        case .kawase(let passes, let karis):
            let support = Double(recipe.parameters.x) / Double(pixelLength)
            let count = Int(min(floor(log2(max(1, support))), Double(min(passes, Self.levelCount(width: width, height: height) - 1))))
            let first = SurfaceBlurStage(kernel: .karis, parameters: SIMD4(recipe.parameters.x * 0.5, 0, 0, 0), mode: karis ? 1 : 0)
            switch count {
            case 0: return ([first], [])
            default:
                let pyramid = try session.pyramid(of: SurfaceBlurStage.self, width: max(1, width / 2), height: max(1, height / 2), pixelFormat: format, levels: count, in: &graph)
                let levels = pyramid.levels
                let largest = Float(1 << count)
                let step = recipe.parameters.x / (largest + 4 * (largest - 1))
                let down = (0..<count).map { index in SurfaceBlurStage(kernel: index == 0 ? .karis : .downsample, parameters: SIMD4(step * Float(1 << index), 0, 0, 0), mode: karis ? 1 : 0) }
                let up = (1...count).reversed().map { index in SurfaceBlurStage(kernel: .upsample, parameters: SIMD4(step * Float(1 << index), 0, 0, 0)) }
                return (down + up, levels + Array(levels.dropLast().reversed()))
            }
        }
    }

    private func surfaceRecipe(context: EffectContext, budget: EffectBudget, raster: CoverageField.Raster?) throws(MetalPipelineError) -> SurfaceBlurRecipe {
        let scale = budget.sampleScale
        let taps = max(1, budget.maxBlurTaps)
        let active = budget.permitsShaders && !(context.reduceTransparency && degradesOnReduceTransparency)
        switch (self, active) {
        case (_, false): return SurfaceBlurRecipe(passes: .sample(.copy))
        case (.variableRadius, true): break
        default: try PassGraph.require(raster == nil, subject: "Effects.SurfaceBlur", message: "A radius texture requires a variable-radius blur")
        }
        switch self {
        case .variableRadius(let maxRadius, let field, let edge):
            let maximum = Float(max(0, maxRadius) * scale)
            let shape = field.layout
            let (reach, geometry, control): (Float, SIMD4<Float>, SIMD4<Float>) =
                switch (raster, field.source) {
                case (nil, .constant(let value)) where value.isFinite: (maximum * min(max(0, field.inverted ? 1 - value : value), 1), SIMD4(1, 0, 0, 0), .zero)
                default: (maximum, shape.geometry, shape.control)
                }
            try PassGraph.require(reach < 0.25 || shape.image == nil || raster != nil, subject: "Effects.SurfaceBlur", message: "Image radius fields need an explicit Metal texture and pixel extent")
            return SurfaceBlurRecipe(passes: .sample(reach < 0.25 ? .copy : .field), parameters: SIMD4(reach, 0, 0, 0), geometry: geometry, coverage: control, edge: edge, taps: taps)
        case .variableMask(let maxRadius, let center, let extent, let cornerRadius, let feather, let inverted):
            let reach = Float(max(0, maxRadius) * scale)
            return SurfaceBlurRecipe(
                passes: .sample(reach < 0.25 ? .copy : .squircle), parameters: SIMD4(reach, Float(center.x), Float(center.y), 0),
                geometry: SIMD4(Float(extent.width), Float(extent.height), Float(max(0, cornerRadius)), Float(max(0.02, feather))), coverage: SIMD4(0, inverted ? 1 : 0, 0, 0), taps: taps)
        case .backdrop(let radius, let saturation, let tint, let opacity):
            let reach = Float(max(0, radius) * scale)
            let saturation = Float(min(max(0, saturation), 2))
            let strength = min(max(0, opacity), 1)
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.surface, opacity: strength), to: .extendedLinearSRGB)
            let neutral = reach < 0.25 && saturation == 1 && color.w == 0
            return SurfaceBlurRecipe(passes: .sample(neutral ? .copy : .backdrop), parameters: SIMD4(reach, saturation, 0, 0), tint: color, taps: taps + 2)
        case .directional(let mode, let strength, let angle, let center):
            let reach = Float(max(0, strength) * scale)
            return SurfaceBlurRecipe(
                passes: .sample(reach < 0.25 ? .copy : .directional), parameters: SIMD4(reach, Float(center.x), Float(center.y), Float(angle.radians)), mode: mode.rawValue, taps: taps + 1)
        case .spectralRainbow(let spread, let angle):
            let reach = Float(max(0, spread) * scale)
            return SurfaceBlurRecipe(passes: .sample(reach < 0.1 ? .copy : .spectral), parameters: SIMD4(reach, Float(angle.radians), 0, 0))
        case .gaussian(let radius, let sigma, let axis, let edge):
            let reach = Float(max(0, radius) * scale)
            return SurfaceBlurRecipe(
                passes: reach < 0.25 ? .sample(.copy) : .gaussian(axis), parameters: SIMD4(reach, 0, 0, Float(Self.deviation(sigma, radius: radius) * scale)), edge: edge, taps: taps)
        case .dualKawase(let radius, let karis, let passes, let edge):
            let reach = Float(max(0, radius) * scale)
            return SurfaceBlurRecipe(passes: reach < 0.25 ? .sample(.copy) : .kawase(Self.kawasePassCount(passes, budget: budget), karis: karis), parameters: SIMD4(reach, 0, 0, 0), edge: edge)
        }
    }
}

extension MTLTexture {
    fileprivate func blurCrop(_ pixelExtent: CGRect?, device: any MTLDevice) throws(MetalPipelineError) -> SIMD4<UInt32> {
        try PassGraph.require(
            self.device === device && textureType == .type2D && pixelFormat.isBlurColor && (usage.isEmpty || usage.contains(.shaderRead)) && !isFramebufferOnly && storageMode != .memoryless,
            subject: "Effects.SurfaceBlur", message: "Blur requires a shader-readable color source on the command-queue device")
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let extent = pixelExtent ?? bounds
        try PassGraph.require(
            extent.size.width > 0 && extent.size.height > 0 && extent.integral == extent && bounds.contains(extent), subject: "Effects.SurfaceBlur",
            message: "The source crop must be nonempty, texel-aligned and inside the source")
        return SIMD4(UInt32(extent.origin.x), UInt32(extent.origin.y), UInt32(extent.width), UInt32(extent.height))
    }
}

extension CoverageField.Raster {
    fileprivate func shaderField(fit override: CoverageField.ImageFit? = nil) throws(MetalPipelineError) -> BlurImageField {
        try PassGraph.require(
            texture.pixelFormat.isBlurColor || [.r8Unorm, .r16Unorm, .r16Float, .r32Float, .rg8Unorm, .rg16Unorm, .rg16Float, .rg32Float, .a8Unorm].contains(texture.pixelFormat),
            subject: "CoverageField", message: "Radius and coverage fields require floating-point or normalized texels")
        try PassGraph.require(
            (texture.usage.isEmpty || texture.usage.contains(.shaderRead)) && !texture.isFramebufferOnly && texture.storageMode != .memoryless, subject: "CoverageField",
            message: "Radius and coverage fields must be shader-readable")
        let feather: Float =
            switch values {
            case .coverage: 0
            case .signedDistance(let width) where width.isFinite && width > 0 && [.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(texture.pixelFormat): width
            case .signedDistance: throw .init(subject: "CoverageField", reason: .invalidPassUsage("Signed distance requires a floating-point texture and a finite, positive feather width"))
            }
        return BlurImageField(extent: try geometry(), fit: UInt32((override ?? fit).rawValue), channel: channel.rawValue, feather: feather, reserved: 0)
    }
}

extension MTLPixelFormat {
    fileprivate var blurIntermediate: MTLPixelFormat { self == .rgba32Float ? .rgba32Float : PixelContract.sdr.pixelFormat(for: .intermediate) }

    fileprivate var isBlurColor: Bool {
        switch self {
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm, .rgba16Unorm, .rgba16Float, .rgba32Float, .bgr10_xr, .bgr10_xr_srgb, .bgra10_xr,
            .bgra10_xr_srgb:
            true
        default: false
        }
    }
}
