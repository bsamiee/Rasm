internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
@unsafe @preconcurrency internal import CoreVideo
internal import Dispatch
internal import Encoding
internal import Foundation
public import Rendering
@unsafe @preconcurrency internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageUpscaler: Sendable {
    public enum Model: Equatable, Sendable {
        case missing
        case downloading(Float)
        case ready
    }

    private static let preparations = SharedTasks<Int, Void, RenderingError>()

    public let factor: Int
    public let tileSize: SIMD2<Int>
    public let overlap: Int
    public let limit: Duration

    public init(factor: Int, tileSize: SIMD2<Int>? = nil, overlap: Int = 64, limit: Duration = .seconds(20)) throws(RenderingError) {
        let largest = Self.largestTile
        let size = tileSize ?? largest
        try RenderingError.require(Self.factors.contains(factor) && all(size .<= largest) && overlap >= 0 && overlap < size.min() && limit > .zero, .parameters)
        self.factor = factor
        self.tileSize = size
        self.overlap = overlap
        self.limit = limit
    }

    public static var factors: [Int] { VTSuperResolutionScalerConfiguration.isSupported ? VTSuperResolutionScalerConfiguration.supportedScaleFactors : [] }

    public static var largestTile: SIMD2<Int> {
        let image = SIMD2<Int>(repeating: 1_920)
        let stated = VTSuperResolutionScalerConfiguration.maximumDimensions.map { size in SIMD2(Int(size.width), Int(size.height)) }
        return pointwiseMin(stated ?? image, image)
    }

    public var model: Model { get throws(RenderingError) { try model(of: configuration(of: tileSize)) } }

    private func model(of configuration: VTSuperResolutionScalerConfiguration) -> Model {
        switch configuration.configurationModelStatus {
        case .ready: .ready
        case .downloading: .downloading(configuration.configurationModelPercentageAvailable)
        case .downloadRequired: .missing
        @unknown default: .missing
        }
    }

    // --- [CONFIGURATION]

    @concurrent public func prepare() async throws(RenderingError) {
        let configuration = try configuration(of: tileSize)
        try await Self.preparations.value(for: factor) { () async throws(RenderingError) in
            switch model(of: configuration) {
            case .ready: ()
            case .downloading: throw .unmet(.requiredInput)
            case .missing: try await RenderingError.bridging(as: RenderingError.renderFailed) { try await configuration.downloadConfigurationModel() }
            }
        }
    }

    private func configuration(of size: SIMD2<Int>) throws(RenderingError) -> VTSuperResolutionScalerConfiguration {
        let least = VTSuperResolutionScalerConfiguration.minimumDimensions.map { size in SIMD2(Int(size.width), Int(size.height)) } ?? .one
        try RenderingError.require(all(size .>= least), .region)
        let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: size.x, frameHeight: size.y, scaleFactor: factor, inputType: .image, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision)
        return try RenderingError.require(configuration, or: .refused(.init(.unsupported, stating: "This Mac enlarges no picture of \(size.x) by \(size.y) pixels \(factor) times")))
    }

    // --- [ENLARGING]

    @concurrent public func upscale(_ image: CIImage, using context: CIContext? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> CIImage {
        let (bounds, width, height) = try image.extent.finitePixelExtent()
        let side = pointwiseMin(SIMD2(width, height), tileSize)
        let configuration = try configuration(of: side)
        try RenderingError.require(configuration.configurationModelStatus == .ready, .requiredInput)
        let buffers = try RenderingError.require(buffers(for: configuration, of: side), or: .refused(.init(.unsupported, stating: "The enlarger takes no format whose depth is known")))
        let layout = BitmapLayout(holding: image)
        let working = layout.needsFullPrecision ? BitmapLayout.rgba32Float : .rgba16Float
        let pixels = try memory.admit(width: width, height: height, bytesPerPixel: factor * factor)
        let coverage = image.isOpaque ? 0 : Int128(pixels) * Int128(working.bitsPerComponent / UInt8.bitWidth)
        let scratch = try memory.admit(width: side.x, height: side.y, bytesPerPixel: working.bytesPerPixel)
        let tiles = product(starts(over: height, by: side.y), starts(over: width, by: side.x)).lazy.map { down, across in
            (region: CGRect(x: across.start, y: down.start, width: side.x, height: side.y), shared: CGSize(width: across.shared, height: down.shared))
        }
        nonisolated(unsafe) let input = try buffer(of: side, buffers.format, buffers.source)
        let first = try buffer(of: side &* factor, buffers.format, buffers.destination)
        let inputSize = unsafe CVPixelBufferGetDataSize(input)
        let held = Int128(inputSize) + Int128(tiles.count) * Int128(CVPixelBufferGetDataSize(first))
        let grant = try await memory.reserve(held + coverage + Int128(scratch))
        defer { extendLifetime(grant) }
        let outputs = try (0..<tiles.count).map { index throws(RenderingError) in index == 0 ? first : try buffer(of: side &* factor, buffers.format, buffers.destination) }
        let source = image.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let opaque = image.isOpaque ? source : source.unpremultiplyingAlpha().settingAlphaOne(in: CGRect(x: 0, y: 0, width: width, height: height))
        let context = context ?? ImageResources.bitmapContext(for: layout)
        let sourceSpace = image.colorSpace.flatMap { space in space.model == .rgb ? space : nil }
        let space = sourceSpace.flatMap(CGColorSpaceCreateExtendedLinearized) ?? PixelColorSpace.extendedLinearDisplayP3.cgColorSpace
        let session = ScalerSession(limit: limit, holding: grant)
        try await session.start(configuration)
        let scale = CGAffineTransform(scaleX: CGFloat(factor), y: CGFloat(factor))
        try await zip(tiles, outputs).async.forEach { tile, output async throws(RenderingError) in
            try await session.schedule.run(on: session.queue) { () throws(RenderingError) in
                defer { extendLifetime(grant) }
                let destination = unsafe CIRenderDestination(pixelBuffer: input)
                destination.colorSpace = space
                _ = try RenderingError.bridging(as: RenderingError.renderFailed) { try context.startTask(toRender: opaque, from: tile.region, to: destination, at: .zero).waitUntilCompleted() }
            }
            try await unsafe session.enlarge(input, into: output)
        }
        let pictures = zip(tiles.reversed(), outputs.reversed()).map { tile, output in
            let shown = CIImage(cvPixelBuffer: output, options: [.colorSpace: space.map { space in space as Any } ?? NSNull()])
            let frame = tile.region.applying(scale)
            return feathered(shown.transformed(by: CGAffineTransform(translationX: frame.minX, y: frame.minY)), in: frame, reach: tile.shared.applying(scale))
        }
        let joined = CIImage.composite(pictures[...])
        let covered = image.isOpaque ? joined : try masked(joined, by: source.clampedToExtent().transformed(by: scale).cropped(to: joined.extent))
        return covered.transformed(by: CGAffineTransform(translationX: bounds.minX * CGFloat(factor), y: bounds.minY * CGFloat(factor)))
    }

    private func starts(over length: Int, by side: Int) -> some RandomAccessCollection<(start: Int, shared: Int)> {
        let last = length - side
        let step = max(1, side - overlap)
        return (0...((last + step - 1) / step)).lazy.map { index in
            let start = min(index * step, last)
            return (start: start, shared: index == 0 ? 0 : (index - 1) * step + side - start)
        }
    }

    private func feathered(_ picture: CIImage, in frame: CGRect, reach: CGSize) -> CIImage {
        let edges = [CGPoint(x: frame.minX + reach.width, y: frame.minY), CGPoint(x: frame.minX, y: frame.minY + reach.height)]
        return edges.filter { end in end != frame.origin }.reduce(picture) { shown, end in
            let ramp = CIFilter.linearGradient()
            (ramp.point0, ramp.point1, ramp.color0, ramp.color1) = (frame.origin, end, .black, .white)
            let blend = CIFilter.blendWithMask()
            (blend.inputImage, blend.backgroundImage, blend.maskImage) = (shown, CIImage(color: .clear).cropped(to: frame), ramp.outputImage)
            return blend.outputImage?.cropped(to: frame) ?? shown
        }
    }

    private func masked(_ picture: CIImage, by coverage: CIImage) throws(RenderingError) -> CIImage {
        let blend = CIFilter.blendWithAlphaMask()
        (blend.inputImage, blend.backgroundImage, blend.maskImage) = (picture, CIImage(color: .clear).cropped(to: picture.extent), coverage)
        return try RenderingError.require(blend.outputImage?.cropped(to: picture.extent), or: .renderFailed(nil))
    }

    // --- [BUFFERS]

    private static func depth(of format: OSType) -> Int? {
        switch CVPixelFormatDescription.Registry.shared[CVPixelFormatType(rawValue: format)]?.planeConfiguration {
        case .nonPlanar(let plane)?: return plane.bitsPerComponent ?? pixelPlane(for: format, at: 0)?.depth
        case .planar(let planes)? where !planes.isEmpty:
            let depths = planes.enumerated().compactMap { index, plane in plane.bitsPerComponent ?? pixelPlane(for: format, at: index)?.depth }
            return depths.count == planes.count ? depths.min() : nil
        default: return pixelPlane(for: format, at: 0)?.depth
        }
    }

    static func deepest<Choice>(of formats: [OSType], resolving resolve: (OSType) -> Choice? = Optional<OSType>.some) -> Choice? {
        let ranked = formats.compactMap { format in depth(of: format).map { depth in (format: format, depth: depth) } }.sorted { left, right in left.depth > right.depth }
        return ranked.firstNonNil { candidate in resolve(candidate.format) }
    }

    private func buffers(for configuration: VTSuperResolutionScalerConfiguration, of side: SIMD2<Int>) -> (format: OSType, source: CVPixelBufferAttributes, destination: CVPixelBufferAttributes)? {
        func resolved(_ format: OSType, _ size: SIMD2<Int>, _ attributes: [String: any Sendable]) -> CVPixelBufferAttributes? {
            let asked = CVPixelBufferAttributes(pixelFormatTypes: [CVPixelFormatType(rawValue: format)], size: CVImageSize(width: size.x, height: size.y), compatibility: .metalTexture)
            return CVPixelBufferAttributes(merging: [asked, CVPixelBufferAttributes(rawAttributes: attributes)])
        }
        return Self.deepest(of: configuration.supportedPixelFormats) { format in
            resolved(format, side, configuration.sourcePixelBufferAttributes).flatMap { source in
                resolved(format, side &* factor, configuration.destinationPixelBufferAttributes).map { destination in (format, source, destination) }
            }
        }
    }

    private func buffer(of size: SIMD2<Int>, _ format: OSType, _ attributes: CVPixelBufferAttributes) throws(RenderingError) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = unsafe CVPixelBufferCreate(kCFAllocatorDefault, size.x, size.y, format, attributes.rawAttributes as CFDictionary, &buffer)
        return try RenderingError.require(status == kCVReturnSuccess ? buffer : nil, or: .renderFailed(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
    }
}

private actor ScalerSession {
    let queue = DispatchSerialQueue(label: "Imaging.Upscaler", qos: .userInitiated)
    let schedule: FrameSchedule
    private let grant: Reservation
    private var started: VTFrameProcessor?

    init(limit: Duration, holding grant: Reservation) { (schedule, self.grant) = (FrameSchedule(depth: 1, limit: limit, access: .process), grant) }

    isolated deinit { started?.endSession() }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    nonisolated func start(_ configuration: VTSuperResolutionScalerConfiguration) async throws(RenderingError) {
        try await schedule.run(on: queue) { [self] () throws(RenderingError) in try assumeIsolated { session in session.begin(configuration) }.get() }
    }

    nonisolated func enlarge(_ input: CVPixelBuffer, into output: CVPixelBuffer) async throws(RenderingError) {
        let frames = (VTFrameProcessorFrame(buffer: input, presentationTimeStamp: .zero), VTFrameProcessorFrame(buffer: output, presentationTimeStamp: .zero))
        let asked = frames.0.flatMap { source in
            frames.1.flatMap { target in
                VTSuperResolutionScalerParameters(sourceFrame: source, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil, submissionMode: .random, destinationFrame: target)
            }
        }
        nonisolated(unsafe) let parameters = try RenderingError.require(asked, or: .unmet(.parameters))
        try await schedule.value { [self] (answer: @escaping @Sendable (Result<Void, RenderingError>) -> Void) in
            queue.async { [self] in assumeIsolated { session in unsafe session.process(parameters, answer) } }
        }
    }

    private func begin(_ configuration: VTSuperResolutionScalerConfiguration) -> Result<Void, RenderingError> {
        Result { () throws(RenderingError) in
            let processor = VTFrameProcessor()
            try RenderingError.bridging(as: RenderingError.renderFailed) { try processor.startSession(configuration: configuration) }
            started = processor
        }
    }

    private func process(_ parameters: VTSuperResolutionScalerParameters, _ answer: @escaping @Sendable (Result<Void, RenderingError>) -> Void) {
        switch started {
        case nil: answer(.failure(.unmet(.requiredInput)))
        case let processor?:
            processor.process(parameters: parameters) { @Sendable [self] parameters, error in
                withExtendedLifetime((self, parameters)) { answer(error.map { error in .failure(.renderFailed(error as NSError)) } ?? .success(())) }
            }
        }
    }
}
