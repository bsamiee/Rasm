internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct SurfaceBlurStage {
    enum Kernel: String {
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
    }

    static let copy = Self(.copy, UInt32.zero)

    let kernel: Kernel
    let record: [UInt8]

    init(_ kernel: Kernel, _ record: some BitwiseCopyable) {
        self.kernel = kernel
        self.record = withUnsafeBytes(of: record) { bytes in unsafe Array(bytes) }
    }
}

private struct SurfaceBlurRecipe {
    enum Passes {
        case copy
        case single(SurfaceBlurStage, support: Float = 0)
        case gaussian([GaussianBlurRecord])
        case kawase(radius: Float, passes: Int, karis: Bool)
    }

    let passes: Passes
    var scalars: [Float] = []
    var edge = BlurEdge.transparent
    var tint = SIMD4<Float>.zero

    var isCopy: Bool {
        switch passes {
        case .copy: true
        case .single, .gaussian, .kawase: false
        }
    }

    var support: Float {
        switch passes {
        case .single(_, let support): support
        case .copy, .gaussian, .kawase: 0
        }
    }
}

extension BlurEffect {
    public enum Source: Sendable {
        case texture(any MTLTexture, colorSpace: PixelColorSpace? = nil, pixelExtent: CGRect? = nil)
        case prepared(PreparedSource)
    }

    public struct PreparedSource: Sendable {
        public let revision: UInt64
        fileprivate let texture: any MTLTexture
        fileprivate let colorSpace: PixelColorSpace
    }

    public static func prepareSource(
        _ source: any MTLTexture, colorSpace: PixelColorSpace, revision: UInt64, using ring: FrameRing, pixelExtent: CGRect? = nil, after producers: [GPUSubmission] = []
    ) async throws(RenderingError) -> PreparedSource {
        let crop = try source.blurCrop(pixelExtent, device: ring.device)
        let encoding = colorSpace.stored(in: source.pixelFormat).displayEncoding
        let pyramid = try ComputeEffectSession(device: ring.device).makePyramid(
            width: crop.width, height: crop.height, pixelFormat: source.pixelFormat.blurIntermediate(on: ring.device), levels: Self.levelCount(width: crop.width, height: crop.height))
        let submission = try await ring.submit(label: "Effects.Blur.Prepare", after: producers) { graph throws(RenderingError) in
            graph.residency.retain(pyramid.texture)
            try EffectLibrary.encode(Self.sourcePasses(source: source, origin: crop.origin, encoding: encoding, levels: pyramid.levels), into: &graph)
        }
        _ = try await submission.completion()
        return PreparedSource(revision: revision, texture: pyramid.texture, colorSpace: encoding.linear == .linearDisplayP3 ? .extendedLinearDisplayP3 : .extendedLinearSRGB)
    }

    // --- [SURFACES]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: .texture(source), destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(
        source: Source, destination: any MTLTexture, context: EffectContext = .idle, budget: EffectBudget, session: ComputeEffectSession, radiusField: CoverageField.Raster? = nil,
        applicationMask: CoverageField.Raster? = nil, into graph: inout PassGraph
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let (texture, colorSpace, pixelExtent, availableLevel): (any MTLTexture, PixelColorSpace, CGRect?, Int) =
            switch source {
            case .texture(let texture, let colorSpace, let extent): (texture, colorSpace ?? context.destination, extent, 0)
            case .prepared(let prepared): (prepared.texture, prepared.colorSpace, nil, prepared.texture.mipmapLevelCount - 1)
            }
        let crop = try texture.blurCrop(pixelExtent, device: device)
        let recipe = try surfaceRecipe(context: context, budget: budget, raster: radiusField)
        let radiusField = recipe.isCopy ? nil : radiusField
        let applicationMask = recipe.isCopy ? nil : applicationMask
        try destination.validateField(inputs: [texture] + [radiusField, applicationMask].compactMap { $0?.texture }, device: device, matchingSize: false)
        try RenderingError.require(session.device === device, .sameDevice)
        try RenderingError.require(destination.pixelFormat.isBlurColor, .pixelFormat(destination.pixelFormat))
        try RenderingError.require(destination.storageMode != .memoryless, .storageMode(destination.storageMode))
        try RenderingError.require((destination.usage.isEmpty || destination.usage.contains(.shaderWrite)) && !destination.isFramebufferOnly, .textureUsage(destination.usage))
        let pixelLength = Float(context.pixelLength)
        let points = SIMD2(Float(destination.width), Float(destination.height)) * pixelLength
        let sampleLengths = points / SIMD2(Float(crop.width), Float(crop.height))
        let sampleLength =
            switch (crop.width, crop.height) {
            case (1, _): sampleLengths.y
            case (_, 1): sampleLengths.x
            default: max(sampleLengths.x, sampleLengths.y)
            }
        let scalars = recipe.scalars + [points.x, points.y, sampleLength, recipe.tint.x, recipe.tint.y, recipe.tint.z, recipe.tint.w]
        try RenderingError.require(scalars.allSatisfy(\.isFinite) && pixelLength > 0 && sampleLength > 0, .parameters)

        let format = texture.pixelFormat.blurIntermediate(on: device)
        let encoding = colorSpace.stored(in: texture.pixelFormat).displayEncoding
        let working = encoding.linear
        let aligned = crop.width == destination.width && crop.height == destination.height
        let uncropped = crop.width == texture.width && crop.height == texture.height
        let filterable = texture.pixelFormat != .rgba32Float || format == .rgba32Float
        let targetLevel = min(Int(ceil(log2(max(1, recipe.support / sampleLength)))), Self.levelCount(width: crop.width, height: crop.height) - 1)
        let importsSource = !(recipe.isCopy && aligned) && !(uncropped && filterable && encoding == working && targetLevel <= availableLevel)
        let pyramid = importsSource ? try session.pyramid(of: PreparedSource.self, width: crop.width, height: crop.height, pixelFormat: format, levels: targetLevel + 1, in: &graph) : nil
        let preparation = pyramid.map { pyramid in Self.sourcePasses(source: texture, origin: crop.origin, encoding: encoding, levels: pyramid.levels) } ?? []
        let input = pyramid?.texture ?? texture

        let (stages, intermediates) = try Self.filterStages(recipe, format: format, destination: destination, pixelLength: pixelLength, session: session, into: &graph)
        let field = try radiusField?.shaderField(fit: coverageFit) ?? BlurRasterRecord()
        let mask = try applicationMask?.shaderField() ?? BlurRasterRecord()
        let path = [input] + intermediates + [destination]
        let filtering = zip(stages, path.adjacentPairs()).enumerated().map { index, pair in
            let (stage, (input, output)) = pair
            let final = index == stages.count - 1
            let direct = final && aligned
            let frame = SurfaceBlurRecord(
                radiusField: field, applicationMask: final ? mask : BlurRasterRecord(), tint: recipe.tint, extent: points, origin: crop.origin, aligned: direct ? 1 : 0,
                size: Int32(stage.record.count), pixelLength: sampleLength, maxLOD: Float(targetLevel), edge: recipe.edge, sourceEncoding: direct ? encoding : working,
                destinationEncoding: final ? context.destination.stored(in: destination.pixelFormat).displayEncoding : working)
            return EffectLibrary.pass(
                stage.kernel.rawValue, textures: [output, input, radiusField?.texture ?? input, final ? applicationMask?.texture ?? input : input, direct ? texture : final ? path[0] : input],
                buffers: [.value(frame), .bytes(stage.record, accesses: [])])
        }
        try EffectLibrary.encode(preparation + filtering, into: &graph, label: "Effects.SurfaceBlur")
    }

    private var coverageFit: CoverageField.ImageFit? {
        switch self {
        case .variableRadius(_, let field, _):
            switch field.source {
            case .image(_, let fit): fit
            case .constant, .linear, .roundedRectangle: nil
            }
        case .dualKawase, .gaussian, .variableMask, .backdrop, .directional, .spectralRainbow: nil
        }
    }

    private static func levelCount(width: Int, height: Int) -> Int { Int.bitWidth - max(width, height).leadingZeroBitCount }

    private static func sourcePasses(source: any MTLTexture, origin: SIMD2<UInt32>, encoding: DisplayEncoding, levels: [any MTLTexture]) -> [Pass] {
        let prepare = EffectLibrary.pass("blur_import_source", textures: [levels[0], source], buffers: [.value(BlurImportRecord(origin: origin, encoding: encoding))])
        let reduce = PlatformImagePass.PyramidReduction.average.rawValue
        return [prepare] + levels.adjacentPairs().map { upper, lower in EffectLibrary.pass("image_pyramid", textures: [lower, upper], buffers: [.value(reduce)]) }
    }

    private static func filterStages(
        _ recipe: SurfaceBlurRecipe, format: MTLPixelFormat, destination: any MTLTexture, pixelLength: Float, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> ([SurfaceBlurStage], [any MTLTexture]) {
        let (width, height) = (destination.width, destination.height)
        switch recipe.passes {
        case .copy: return ([.copy], [])
        case .single(let stage, _): return ([stage], [])
        case .gaussian(let axes):
            let intermediates = try axes.dropFirst().prefix(1).map { _ throws(RenderingError) in
                try session.resources(of: GaussianBlurRecord.self, for: (width, height, format), in: graph) { () throws(RenderingError) in
                    try session.makeTexture(width: width, height: height, pixelFormat: format, label: "Effects.GaussianBlur.Intermediate")
                }
            }
            return (axes.map { axis in SurfaceBlurStage(.gaussian, axis) }, intermediates)
        case .kawase(let radius, let passes, let karis):
            let count = Int(min(floor(log2(max(1, radius / pixelLength))), Float(min(passes, Self.levelCount(width: width, height: height) - 1))))
            let weighted: UInt32 = karis ? 1 : 0
            switch count {
            case 0: return ([SurfaceBlurStage(.karis, BlurStageRecord(radius: radius * 0.5, karis: weighted))], [])
            default:
                let levels = try session.pyramid(of: BlurStageRecord.self, width: max(1, width / 2), height: max(1, height / 2), pixelFormat: format, levels: count, in: &graph).levels
                let largest = Float(1 << count)
                let step = radius / (largest + 4 * (largest - 1))
                let down = (0..<count).map { index in SurfaceBlurStage(index == 0 ? .karis : .downsample, BlurStageRecord(radius: step * Float(1 << index), karis: index == 0 ? weighted : 0)) }
                let up = (1...count).reversed().map { index in SurfaceBlurStage(.upsample, BlurStageRecord(radius: step * Float(1 << index), karis: 0)) }
                return (down + up, levels + levels.dropLast().reversed())
            }
        }
    }

    private func surfaceRecipe(context: EffectContext, budget: EffectBudget, raster: CoverageField.Raster?) throws(RenderingError) -> SurfaceBlurRecipe {
        let taps = Float(max(1, budget.maxBlurTaps))
        let active = budget.permitsShaders && !(context.reduceTransparency && degradesOnReduceTransparency)
        let isVariableRadius: Bool =
            switch self {
            case .variableRadius: true
            case .dualKawase, .gaussian, .variableMask, .backdrop, .directional, .spectralRainbow: false
            }
        try RenderingError.require(!active || isVariableRadius || raster == nil, .parameters)
        switch active ? self : nil {
        case nil: return SurfaceBlurRecipe(passes: .copy)
        case .variableRadius(let maxRadius, let field, let edge):
            let maximum = Self.reach(maxRadius, budget)
            let (reach, coverage): (Float, CoverageRecord) =
                switch (raster, field.source) {
                case (nil, .constant(let value)) where value.isFinite: (maximum * min(max(0, field.inverted ? 1 - value : value), 1), CoverageField().record)
                default: (maximum, field.record)
                }
            try RenderingError.require(reach < 0.25 || field.image == nil || raster != nil, .parameters)
            let stage = SurfaceBlurStage(.field, FieldBlurRecord(coverage: coverage, radius: reach, taps: taps, edge: edge.code))
            return SurfaceBlurRecipe(
                passes: reach < 0.25 ? .copy : .single(stage, support: reach / taps.squareRoot()),
                scalars: [reach, coverage.shape.x, coverage.shape.y, coverage.shape.z, coverage.shape.w, coverage.radius, coverage.feather])
        case .variableMask(let radius, let center, let extent, let corner, let feather, let inverted):
            let record = Self.mask(radius: radius, center: center, extent: extent, corner: corner, feather: feather, inverted: inverted, budget: budget)
            return SurfaceBlurRecipe(
                passes: record.radius < 0.25 ? .copy : .single(.init(.squircle, record), support: record.radius / taps.squareRoot()),
                scalars: [record.radius, record.center.x, record.center.y, record.halfExtent.x, record.halfExtent.y, record.corner, record.feather])
        case .backdrop(let radius, let saturation, let tint, let opacity):
            let record = Self.backdrop(radius: radius, saturation: saturation, budget: budget)
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.surface, opacity: min(max(0, opacity), 1)), to: .extendedLinearSRGB)
            let neutral = record.radius < 0.25 && record.saturation == 1 && color.w == 0
            return SurfaceBlurRecipe(
                passes: neutral ? .copy : .single(.init(.backdrop, record), support: record.radius / record.taps.squareRoot()), scalars: [record.radius, record.saturation], tint: color)
        case .directional(let mode, let strength, let angle, let center):
            let record = Self.directional(mode: mode, strength: strength, angle: angle, center: center, budget: budget)
            return SurfaceBlurRecipe(passes: record.radius < 0.25 ? .copy : .single(.init(.directional, record)), scalars: [record.radius, record.center.x, record.center.y, record.angle])
        case .spectralRainbow(let spread, let angle):
            let record = Self.spectral(spread: spread, angle: angle, budget: budget)
            return SurfaceBlurRecipe(passes: Self.reach(spread, budget) < 0.1 ? .copy : .single(.init(.spectral, record)), scalars: [record.axis.x, record.axis.y])
        case .gaussian(let radius, let sigma, let axis, let edge):
            let records = axis.spatialOrder.map { axis in Self.gaussianRecord(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget) }
            let reach = Self.reach(radius, budget)
            return SurfaceBlurRecipe(passes: reach < 0.25 ? .copy : .gaussian(records), scalars: [reach] + records.map(\.sigma))
        case .dualKawase(let radius, let karis, let passes, let edge):
            let reach = Self.reach(radius, budget)
            return SurfaceBlurRecipe(passes: reach < 0.25 ? .copy : .kawase(radius: reach, passes: Self.kawasePassCount(passes, budget: budget), karis: karis), scalars: [reach], edge: edge.code)
        }
    }
}

extension MTLTexture {
    fileprivate func blurCrop(_ pixelExtent: CGRect?, device: any MTLDevice) throws(RenderingError) -> (origin: SIMD2<UInt32>, width: Int, height: Int) {
        try RenderingError.require(self.device === device, .sameDevice)
        try RenderingError.require(textureType == .type2D, .textureType(textureType))
        try RenderingError.require(pixelFormat.isBlurColor, .pixelFormat(pixelFormat))
        try RenderingError.require(storageMode != .memoryless, .storageMode(storageMode))
        try RenderingError.require((usage.isEmpty || usage.contains(.shaderRead)) && !isFramebufferOnly, .textureUsage(usage))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let extent = pixelExtent ?? bounds
        try RenderingError.require(extent.size.width > 0 && extent.size.height > 0 && extent.integral == extent && bounds.contains(extent), .region)
        return (SIMD2(UInt32(extent.origin.x), UInt32(extent.origin.y)), Int(extent.width), Int(extent.height))
    }
}

extension CoverageField.Raster {
    fileprivate func shaderField(fit override: CoverageField.ImageFit? = nil) throws(RenderingError) -> BlurRasterRecord {
        try RenderingError.require(
            texture.pixelFormat.isBlurColor || [.r8Unorm, .r16Unorm, .r16Float, .r32Float, .rg8Unorm, .rg16Unorm, .rg16Float, .rg32Float, .a8Unorm].contains(texture.pixelFormat),
            .pixelFormat(texture.pixelFormat))
        try RenderingError.require(texture.storageMode != .memoryless, .storageMode(texture.storageMode))
        try RenderingError.require((texture.usage.isEmpty || texture.usage.contains(.shaderRead)) && !texture.isFramebufferOnly, .textureUsage(texture.usage))
        let feather: Float =
            switch values {
            case .coverage: 0
            case .signedDistance where ![.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(texture.pixelFormat): throw .init(.unmet(.pixelFormat(texture.pixelFormat)))
            case .signedDistance(let width) where width.isFinite && width > 0: width
            case .signedDistance: throw .init(.unmet(.parameters))
            }
        return BlurRasterRecord(extent: try geometry(), fit: (override ?? fit).coverage, channel: channel.code, feather: feather)
    }
}

extension CoverageField.Raster.Channel {
    fileprivate var code: TextureChannel {
        switch self {
        case .red: .red
        case .green: .green
        case .blue: .blue
        case .alpha: .alpha
        }
    }
}

extension MTLPixelFormat {
    fileprivate func blurIntermediate(on device: any MTLDevice) -> Self {
        self == .rgba32Float && device.supports32BitFloatFiltering ? .rgba32Float : PixelContract.sdr.pixelFormat(for: .intermediate)
    }

    fileprivate var isBlurColor: Bool {
        switch self {
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm, .rgba16Unorm, .rgba16Float, .rgba32Float, .bgr10_xr, .bgr10_xr_srgb, .bgra10_xr,
            .bgra10_xr_srgb:
            true
        default: false
        }
    }
}
