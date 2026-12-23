internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

private struct SurfaceBlurStage {
    enum Kernel: String {
        case copy = "blur_surface_copy"
        case field = "blur_surface_field"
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

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        return PreparedSource(revision: revision, texture: pyramid.texture, colorSpace: colorSpace.linear)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: .texture(source), destination: destination, budget: budget, session: session, into: &graph, context: context) }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    {
        let field = image.map { texture in Coverage.Raster(texture, pixelExtent: CGRect(x: 0, y: 0, width: texture.width, height: texture.height)) }
        let session = ComputeEffectSession(device: graph.commandQueue.device)
        try encode(source: .texture(source), destination: destination, budget: budget, session: session, into: &graph, context: context, radiusField: field)
    }

    public func encode(
        source: Source, destination: any MTLTexture, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph, context: EffectContext = .idle,
        radiusField: Coverage.Raster? = nil, applicationMask: Coverage.Raster? = nil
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
        let support = recipe.support / sampleLength
        let cell = hypot(sqrt(12.0 / 5.0) * support, sqrt(1.0 / 5.0))
        let targetLevel = Int(min(ceil(log2(max(1, cell))), Float(Self.levelCount(width: crop.width, height: crop.height) - 1)))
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

    private var coverageFit: Coverage.ImageFit? {
        switch self {
        case .progressive(let radius, _): radius.follows?.picture?.fit
        case .dualKawase, .gaussian, .backdrop, .directional, .spectralRainbow: nil
        }
    }

    internal static func levelCount(width: Int, height: Int) -> Int { Int.bitWidth - max(width, height).leadingZeroBitCount }

    internal static func sourcePasses(source: any MTLTexture, origin: SIMD2<UInt32>, encoding: DisplayEncoding, levels: [any MTLTexture]) -> [Pass] {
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
                try session.resources(of: GaussianBlurRecord.self, for: (width, height, format), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.GaussianBlur.Intermediate")
                }
            }
            return (axes.map { axis in SurfaceBlurStage(.gaussian, axis) }, intermediates)
        case .kawase(let radius, let passes, let karis):
            let reach = radius / pixelLength
            let stride = 1 + reach / 5
            let levels = max(Float(passes), ceil(log2(stride)))
            let depth = Float(Self.levelCount(width: width, height: height) - 1)
            let count = Int(min(floor(log2(max(1, reach))), levels, depth))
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

    private func surfaceRecipe(context: EffectContext, budget: EffectBudget, raster: Coverage.Raster?) throws(RenderingError) -> SurfaceBlurRecipe {
        let taps = Float(max(1, budget.maxBlurTaps))
        let active = isEnabled(context: context, budget: budget)
        let acceptsRadiusField: Bool =
            switch self {
            case .progressive: true
            case .dualKawase, .gaussian, .backdrop, .directional, .spectralRainbow: false
            }
        try RenderingError.require(!active || acceptsRadiusField || raster == nil, .parameters)
        switch active ? self : nil {
        case nil: return SurfaceBlurRecipe(passes: .copy)
        case .progressive(let number, let edge):
            let radius = number.record(at: context.time, scale: budget.sampleScale)
            let (reach, coverage) = (abs(radius.value), radius.coverage)
            try RenderingError.require(reach < 0.25 || number.follows?.picture == nil || raster != nil, .parameters)
            let stage = SurfaceBlurStage(.field, FieldBlurRecord(radius: radius, taps: taps, edge: edge))
            return SurfaceBlurRecipe(
                passes: reach < 0.25 ? .copy : .single(stage, support: reach * 0.5),
                scalars: [reach, radius.least, coverage.shape.x, coverage.shape.y, coverage.shape.z, coverage.shape.w, coverage.radius, coverage.feather])
        case .backdrop(let radius, let saturation, let tint, let opacity, let falloff, let brightness):
            let record = Self.backdrop(radius: radius, saturation: saturation, falloff: falloff, brightness: brightness, budget: budget)
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.surface, opacity: min(max(0, opacity), 1)), to: .extendedLinearSRGB)
            let neutral = record.radius < 0.25 && record.saturation == 1 && record.brightness == 1 && color.w == 0
            return SurfaceBlurRecipe(
                passes: neutral ? .copy : .single(.init(.backdrop, record), support: record.radius * record.falloff), scalars: [record.radius, record.saturation, record.falloff, record.brightness],
                tint: color)
        case .directional(let mode, let strength, let angle, let center, let taper, let edge):
            let record = Self.directional(mode: mode, strength: strength, angle: angle, center: center, taper: taper, edge: edge, budget: budget)
            return SurfaceBlurRecipe(
                passes: record.radius < 0.25 ? .copy : .single(.init(.directional, record)), scalars: [record.radius, record.center.x, record.center.y, record.angle, record.taper])
        case .spectralRainbow(let spread, let angle, let edge):
            let record = Self.spectral(spread: spread, angle: angle, edge: edge, budget: budget)
            return SurfaceBlurRecipe(passes: Self.reach(spread, budget) < 0.1 ? .copy : .single(.init(.spectral, record)), scalars: [record.axis.x, record.axis.y])
        case .gaussian(let radius, let sigma, let axis, let edge):
            let records = axis.spatialOrder.map { axis in Self.gaussianRecord(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget) }
            let reach = Self.reach(radius, budget)
            let passes: SurfaceBlurRecipe.Passes =
                switch records.first {
                case _ where reach < 0.25: .copy
                case let gaussian? where axis == .both && reach > 2 * gaussian.taps * Float(context.pixelLength):
                    .single(.init(.field, FieldBlurRecord(radius: Varying(Double(2 * gaussian.sigma)).record(at: context.time), taps: gaussian.taps, edge: gaussian.edge)), support: gaussian.sigma)
                default: .gaussian(records)
                }
            return SurfaceBlurRecipe(passes: passes, scalars: [reach] + records.map(\.sigma))
        case .dualKawase(let radius, let karis, let passes, let edge):
            let reach = Self.reach(radius, budget)
            return SurfaceBlurRecipe(passes: reach < 0.25 ? .copy : .kawase(radius: reach, passes: Self.kawasePassCount(passes, budget: budget), karis: karis), scalars: [reach], edge: edge)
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

extension Coverage.Raster {
    fileprivate func shaderField(fit override: Coverage.ImageFit? = nil) throws(RenderingError) -> BlurRasterRecord {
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
        return BlurRasterRecord(extent: try geometry(), fit: (override ?? fit).kind, channel: channel, feather: feather)
    }
}

extension MTLPixelFormat {
    internal func blurIntermediate(on device: any MTLDevice) -> Self { self == .rgba32Float && device.supports32BitFloatFiltering ? .rgba32Float : PixelContract.sdr.pixelFormat(for: .intermediate) }

    fileprivate var isBlurColor: Bool {
        switch self {
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm, .rgba16Unorm, .rgba16Float, .rgba32Float, .bgr10_xr, .bgr10_xr_srgb, .bgra10_xr,
            .bgra10_xr_srgb:
            true
        default: false
        }
    }
}
