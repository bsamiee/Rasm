internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

extension BlurEffect {
    public struct Recipe: Sendable {
        internal struct Stage: Sendable {
            internal enum Kernel: String {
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

            fileprivate static let copy = Self(.copy, UInt32.zero)

            fileprivate let kernel: Kernel
            fileprivate let record: [UInt8]

            internal init(_ kernel: Kernel, _ record: some BitwiseCopyable) {
                self.kernel = kernel
                self.record = withUnsafeBytes(of: record) { bytes in unsafe Array(bytes) }
            }
        }

        internal enum Passes: Sendable {
            case copy
            case single(Stage, support: Float = 0)
            case gaussian([GaussianBlurRecord])
            case kawase(radius: Float, passes: Int, karis: Bool)
        }

        internal enum FieldUse {
            case refused
            case optional
            case required
        }

        internal var passes: Passes
        internal var scalars: [Float] = []
        internal var edge = BlurEdge.transparent
        internal var tint = SIMD4<Float>.zero
        internal var field = FieldUse.refused
        internal var fit: Coverage.ImageFit?

        fileprivate var isCopy: Bool {
            switch passes {
            case .copy: true
            case .single, .gaussian, .kawase: false
            }
        }

        fileprivate var support: Float {
            switch passes {
            case .single(_, let support): support
            case .copy, .gaussian, .kawase: 0
            }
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
        let pyramid = try MipPyramid(width: crop.width, height: crop.height, pixelFormat: source.pixelFormat.blurIntermediate(on: ring.device), on: ring.device)
        let submission = try await ring.submit(label: "Effects.Blur.Prepare", after: producers) { graph throws(RenderingError) in
            graph.residency.retain(pyramid.texture)
            try EffectLibrary.encode(Self.sourcePasses(source: source, origin: crop.origin, encoding: encoding, into: pyramid), into: &graph)
        }
        _ = try await submission.completion()
        return PreparedSource(revision: revision, texture: pyramid.texture, colorSpace: colorSpace.linear)
    }

    internal static func sourcePasses(source: any MTLTexture, origin: SIMD2<UInt32>, encoding: DisplayEncoding, into pyramid: MipPyramid) throws(RenderingError) -> [Pass] {
        try pyramid.passes { base in EffectLibrary.pass("blur_import_source", textures: [base, source], buffers: [.value(BlurImportRecord(origin: origin, encoding: encoding))]) }
    }

    fileprivate static func filterStages(
        _ recipe: Recipe, format: MTLPixelFormat, destination: any MTLTexture, pixelLength: Float, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> ([Recipe.Stage], [any MTLTexture]) {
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
            return (axes.map { axis in Recipe.Stage(.gaussian, axis) }, intermediates)
        case .kawase(let radius, let passes, let karis):
            let reach = radius / pixelLength
            let stride = 1 + reach / 5
            let levels = max(Float(passes), ceil(log2(stride)))
            let depth = Float(MipPyramid.levelCount(width: width, height: height) - 1)
            let count = Int(min(floor(log2(max(1, reach))), levels, depth))
            let weighted: UInt32 = karis ? 1 : 0
            switch count {
            case 0: return ([Recipe.Stage(.karis, BlurStageRecord(radius: radius * 0.5, karis: weighted))], [])
            default:
                let levels = try session.pyramid(of: BlurStageRecord.self, width: max(1, width / 2), height: max(1, height / 2), pixelFormat: format, levels: count, in: graph).levels
                let largest = Float(1 << count)
                let step = radius / (largest + 4 * (largest - 1))
                let down = (0..<count).map { index in Recipe.Stage(index == 0 ? .karis : .downsample, BlurStageRecord(radius: step * Float(1 << index), karis: index == 0 ? weighted : 0)) }
                let up = (1...count).reversed().map { index in Recipe.Stage(.upsample, BlurStageRecord(radius: step * Float(1 << index), karis: 0)) }
                return (down + up, levels + levels.dropLast().reversed())
            }
        }
    }
}

extension SurfaceBlurEffect {
    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let field = image.map { texture in Coverage.Raster(texture) }
        try encode(source: .texture(source), destination: destination, budget: budget, session: session, into: &graph, context: context, radiusField: field)
    }

    public func encode(
        source: BlurEffect.Source, destination: any MTLTexture, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph, context: EffectContext = .idle,
        radiusField: Coverage.Raster? = nil, applicationMask: Coverage.Raster? = nil
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let (texture, colorSpace, pixelExtent, availableLevel): (any MTLTexture, PixelColorSpace, CGRect?, Int) =
            switch source {
            case .texture(let texture, let colorSpace, let extent): (texture, colorSpace ?? context.destination, extent, 0)
            case .prepared(let prepared): (prepared.texture, prepared.colorSpace, nil, prepared.texture.mipmapLevelCount - 1)
            }
        let crop = try texture.blurCrop(pixelExtent, device: device)
        let active = isEnabled(context: context, budget: budget)
        let recipe = try active ? recipe(context: context, budget: budget) : BlurEffect.Recipe(passes: .copy)
        let fits =
            switch recipe.field {
            case .refused: !active || radiusField == nil
            case .optional: true
            case .required: radiusField != nil
            }
        try RenderingError.require(fits, .parameters)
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
        let targetLevel = Int(min(ceil(log2(max(1, cell))), Float(MipPyramid.levelCount(width: crop.width, height: crop.height) - 1)))
        let importsSource = !(recipe.isCopy && aligned) && !(uncropped && filterable && encoding == working && targetLevel <= availableLevel)
        let pyramid = importsSource ? try session.pyramid(of: BlurEffect.PreparedSource.self, width: crop.width, height: crop.height, pixelFormat: format, levels: targetLevel + 1, in: graph) : nil
        let preparation = try pyramid.map { pyramid throws(RenderingError) in try BlurEffect.sourcePasses(source: texture, origin: crop.origin, encoding: encoding, into: pyramid) } ?? []
        let input = pyramid?.texture ?? texture

        let (stages, intermediates) = try BlurEffect.filterStages(recipe, format: format, destination: destination, pixelLength: pixelLength, session: session, into: &graph)
        let field = try radiusField?.record(fit: recipe.fit) ?? CoverageRasterRecord()
        let mask = try applicationMask?.record() ?? CoverageRasterRecord()
        let path = [input] + intermediates + [destination]
        let filtering = zip(stages, path.adjacentPairs()).enumerated().map { index, pair in
            let (stage, (input, output)) = pair
            let final = index == stages.count - 1
            let direct = final && aligned
            let frame = SurfaceBlurRecord(
                radiusField: field, applicationMask: final ? mask : CoverageRasterRecord(), tint: recipe.tint, extent: points, origin: crop.origin, aligned: direct ? 1 : 0,
                size: Int32(stage.record.count), pixelLength: sampleLength, maxLOD: Float(targetLevel), edge: recipe.edge, sourceEncoding: direct ? encoding : working,
                destinationEncoding: final ? context.destination.stored(in: destination.pixelFormat).displayEncoding : working)
            return EffectLibrary.pass(
                stage.kernel.rawValue, textures: [output, input, radiusField?.texture ?? input, final ? applicationMask?.texture ?? input : input, direct ? texture : final ? path[0] : input],
                buffers: [.value(frame), .bytes(stage.record, accesses: [])])
        }
        try EffectLibrary.encode(preparation + filtering, into: &graph, label: "Effects.SurfaceBlur")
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

extension MTLPixelFormat {
    internal func blurIntermediate(on device: any MTLDevice) -> Self { self == .rgba32Float && device.supports32BitFloatFiltering ? .rgba32Float : PixelContract.sdr.pixelFormat(for: .intermediate) }

    internal var isBlurColor: Bool {
        switch self {
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm, .rgba16Unorm, .rgba16Float, .rgba32Float, .bgr10_xr, .bgr10_xr_srgb, .bgra10_xr,
            .bgra10_xr_srgb:
            true
        default: false
        }
    }
}
