internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import CoreMedia
internal import CoreVideo
internal import Dispatch
internal import Encoding
internal import Foundation
public import Rendering
internal import VideoToolbox

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageUpscaler: Sendable {
    public enum Model: Equatable, Sendable {
        case missing
        case downloading(Float)
        case ready
    }

    public enum Mode: CaseIterable, Sendable {
        case quality
        case lowLatency

        public var factors: [Int] {
            switch self {
            case .quality: VTSuperResolutionScalerConfiguration.isSupported ? VTSuperResolutionScalerConfiguration.supportedScaleFactors : []
            case .lowLatency: VTLowLatencySuperResolutionScalerConfiguration.isSupported ? VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors.compactMap { Int(exactly: $0) } : []
            }
        }

        fileprivate func parameters(from source: VTFrameProcessorFrame, to target: VTFrameProcessorFrame) throws(RenderingError) -> any VTFrameProcessorParameters {
            switch self {
            case .lowLatency: VTLowLatencySuperResolutionScalerParameters(sourceFrame: source, destinationFrame: target)
            case .quality:
                try RenderingError.require(
                    VTSuperResolutionScalerParameters(sourceFrame: source, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil, submissionMode: .random, destinationFrame: target),
                    or: .unmet(.parameters))
            }
        }
    }

    private static let preparations = SharedTasks<Int, Void, RenderingError>()

    public let factor: Int
    public let mode: Mode
    public let tileSize: SIMD2<Int>
    public let overlap: Int
    public let limit: Duration

    public init(factor: Int, mode: Mode = .quality, tileSize: SIMD2<Int>? = nil, overlap: Int = 64, limit: Duration = .seconds(20)) throws(RenderingError) {
        try RenderingError.require(mode.factors.contains(factor) && overlap >= 0 && limit > .zero, .parameters)
        let size: SIMD2<Int>
        switch mode {
        case .quality:
            let largest = Self.largestTile
            size = tileSize ?? largest
            try RenderingError.require(all(size .<= largest) && all(size .>= Self.minimumTile), .parameters)
        case .lowLatency:
            let scale = Float(factor)
            let side = try RenderingError.require(VTLowLatencySuperResolutionScalerConfiguration.maximumDimension(forSpatialScaleFactor: scale), or: .unmet(.parameters))
            let pixels = try RenderingError.require(VTLowLatencySuperResolutionScalerConfiguration.maximumPixelCount(forSpatialScaleFactor: scale), or: .unmet(.parameters))
            size = tileSize ?? SIMD2(repeating: min(side, Int(Double(pixels).squareRoot())))
            try RenderingError.require(size.max() <= side && Int128(size.x) * Int128(size.y) <= Int128(pixels), .parameters)
            try RenderingError.require(size.min() > 0 && VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: size.x, frameHeight: size.y).contains(scale), .region)
        }
        try RenderingError.require(overlap < size.min(), .parameters)
        self.factor = factor
        self.mode = mode
        self.tileSize = size
        self.overlap = overlap
        self.limit = limit
    }

    public static var factors: [Int] { Mode.quality.factors }

    private static var minimumTile: SIMD2<Int> { VTSuperResolutionScalerConfiguration.minimumDimensions.map { SIMD2(Int($0.width), Int($0.height)) } ?? .one }

    public static var largestTile: SIMD2<Int> {
        let image = SIMD2<Int>(repeating: 1_920)
        let stated = VTSuperResolutionScalerConfiguration.maximumDimensions.map { size in SIMD2(Int(size.width), Int(size.height)) }
        return pointwiseMin(stated ?? image, image)
    }

    public var model: Model { get throws(RenderingError) { mode == .quality ? try quality(of: tileSize).model : .ready } }

    // --- [CONFIGURATION]

    @concurrent public func prepare() async throws(RenderingError) {
        try RenderingError.checkCancellation()
        switch mode {
        case .lowLatency: return
        case .quality:
            let (configuration, model) = try quality(of: tileSize)
            try await Self.preparations.value(for: factor) { () async throws(RenderingError) in
                switch model {
                case .ready: ()
                case .downloading: throw .unmet(.requiredInput)
                case .missing: try await RenderingError.bridging(as: RenderingError.renderFailed) { try await configuration.downloadConfigurationModel() }
                }
            }
        }
    }

    private func quality(of size: SIMD2<Int>) throws(RenderingError) -> (configuration: VTSuperResolutionScalerConfiguration, model: Model) {
        let requested = VTSuperResolutionScalerConfiguration(
            frameWidth: size.x, frameHeight: size.y, scaleFactor: factor, inputType: .image, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision)
        let configuration = try RenderingError.require(requested, or: .refused(.init(.unsupported, stating: "This Mac enlarges no picture of \(size.x) by \(size.y) pixels \(factor) times")))
        let model: Model =
            switch configuration.configurationModelStatus {
            case .ready: .ready
            case .downloading: .downloading(configuration.configurationModelPercentageAvailable)
            case .downloadRequired: .missing
            @unknown default: .missing
            }
        return (configuration, model)
    }

    // --- [ENLARGING]

    @concurrent public func upscale(_ image: CIImage, using context: CIContext? = nil, within memory: PixelBudget = .memory) async throws(RenderingError) -> CIImage {
        try RenderingError.checkCancellation()
        let (bounds, width, height) = try image.extent.finitePixelExtent()
        let pixels = try memory.admit(width: width, height: height, bytesPerPixel: factor * factor)
        let clipped = pointwiseMin(SIMD2(width, height), tileSize)
        let side: SIMD2<Int> =
            switch mode {
            case .quality: pointwiseMax(clipped, Self.minimumTile)
            case .lowLatency where clipped == tileSize: tileSize
            case .lowLatency: VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: clipped.x, frameHeight: clipped.y).contains(Float(factor)) ? clipped : tileSize
            }
        let columns = starts(over: width, by: side.x)
        let rows = starts(over: height, by: side.y)
        let layout = BitmapLayout(holding: image)
        let working = BitmapLayout(layout.floating.depth)
        let isOpaque = image.isOpaque
        let coverage = isOpaque ? 0 : Int128(pixels) * Int128(working.bitsPerComponent / UInt8.bitWidth)
        let scratch = try memory.admit(width: side.x, height: side.y, bytesPerPixel: working.bytesPerPixel)
        let session = try await session(size: side, count: columns.count * rows.count, extra: coverage + Int128(scratch), within: memory)
        defer { extendLifetime(session) }
        let source = image.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)).clampedToExtent()
        let area = CGRect(x: 0, y: 0, width: max(width, side.x), height: max(height, side.y))
        let opaque = isOpaque ? source : source.unpremultiplyingAlpha().settingAlphaOne(in: area)
        let context = context ?? ImageResources.bitmapContext(for: layout)
        let sourceSpace = image.colorSpace.flatMap { space in space.model == .rgb ? space : nil }
        let space = sourceSpace.flatMap(CGColorSpaceCreateExtendedLinearized) ?? PixelColorSpace.extendedLinearDisplayP3.cgColorSpace
        try await product(rows, columns).enumerated().async.forEach { index, tile async throws(RenderingError) in
            let region = CGRect(x: tile.1.start, y: tile.0.start, width: side.x, height: side.y)
            try await session.enlarge(opaque, in: region, at: index, using: context, space: space)
        }
        try RenderingError.checkCancellation()
        let scale = CGAffineTransform(scaleX: CGFloat(factor), y: CGFloat(factor))
        let pictures = try await session.finish(in: space)
        let strips = try rows.enumerated().reversed().map { row, down throws(RenderingError) in
            try RenderingError.checkCancellation()
            let parts = try columns.enumerated().reversed().map { column, across throws(RenderingError) in
                let frame = CGRect(x: across.start, y: down.start, width: side.x, height: side.y).applying(scale)
                let picture = pictures[row * columns.count + column].transformed(by: CGAffineTransform(translationX: frame.minX, y: frame.minY))
                return try feathered(picture, by: CGSize(width: across.shared * factor, height: 0))
            }
            return try feathered(CIImage.composite(parts[...]), by: CGSize(width: 0, height: down.shared * factor))
        }
        let joined = CIImage.composite(strips[...])
        let covered = isOpaque ? joined : try masked(joined, by: source.transformed(by: scale))
        let result = covered.transformed(by: CGAffineTransform(translationX: bounds.minX * CGFloat(factor), y: bounds.minY * CGFloat(factor)))
        return result.cropped(to: image.extent.applying(scale))
    }

    private func starts(over length: Int, by side: Int) -> some RandomAccessCollection<(start: Int, shared: Int)> {
        let last = max(0, length - side)
        let step = max(1, side - overlap)
        let end = last == 0 ? 0 : 1 + (last - 1) / step
        return (0...end).lazy.map { index in
            let start = index == end ? last : index * step
            return (start: start, shared: index == 0 ? 0 : (index - 1) * step + side - start)
        }
    }

    private func feathered(_ picture: CIImage, by reach: CGSize) throws(RenderingError) -> CIImage {
        switch reach {
        case .zero: return picture
        default:
            let frame = picture.extent
            let ramp = CIFilter.linearGradient()
            (ramp.point0, ramp.point1, ramp.color0, ramp.color1) = (frame.origin, CGPoint(x: frame.minX + reach.width, y: frame.minY + reach.height), .clear, .white)
            return try masked(picture, by: RenderingError.require(ramp.outputImage, or: .renderFailed(nil)))
        }
    }

    private func masked(_ picture: CIImage, by coverage: CIImage) throws(RenderingError) -> CIImage {
        try RenderingError.require(CIBlendKernel.sourceIn.apply(foreground: picture, background: coverage)?.cropped(to: picture.extent), or: .renderFailed(nil))
    }

    // --- [BUFFERS]

    static func deepest<Choice>(of formats: [OSType], resolving resolve: (OSType) -> Choice? = Optional<OSType>.some) -> Choice? {
        let ranked = formats.compactMap { format in CVPixelFormatType(rawValue: format).componentDepth.map { (format: format, depth: $0) } }.sorted { left, right in left.depth > right.depth }
        return ranked.firstNonNil { candidate in resolve(candidate.format) }
    }

    private func session(size: SIMD2<Int>, count: Int, extra: Int128, within memory: PixelBudget) async throws(RenderingError) -> Session {
        func resolved(_ format: OSType, _ size: SIMD2<Int>, _ attributes: [String: any Sendable]) -> CVPixelBufferCreationAttributes? {
            var asked = CVPixelBufferAttributes(pixelFormatTypes: [CVPixelFormatType(rawValue: format)], size: CVImageSize(width: size.x, height: size.y), compatibility: .metalTexture)
            asked.backing = .ioSurface
            return CVPixelBufferAttributes(merging: [asked, CVPixelBufferAttributes(rawAttributes: attributes)]).flatMap { CVPixelBufferCreationAttributes($0) }
        }
        let processor: any VTFrameProcessorConfiguration
        let formats: [OSType]
        switch mode {
        case .quality:
            let (configuration, model) = try quality(of: size)
            try RenderingError.require(model == .ready, .requiredInput)
            (processor, formats) = (configuration, configuration.supportedPixelFormats)
        case .lowLatency:
            let configuration = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: size.x, frameHeight: size.y, scaleFactor: Float(factor))
            (processor, formats) = (configuration, configuration.supportedPixelFormats)
        }
        let buffers = Self.deepest(of: formats) { format in
            resolved(format, size, processor.sourcePixelBufferAttributes).flatMap { source in
                resolved(format, size &* factor, processor.destinationPixelBufferAttributes).map { destination in (source, destination) }
            }
        }
        let (source, destination) = try RenderingError.require(buffers, or: .refused(.init(.unsupported, stating: "The enlarger takes no format whose depth is known")))
        let estimate = extra + source.estimatedBytes + Int128(count) * destination.estimatedBytes
        func allocated(_ bytes: Int128) async throws(RenderingError) -> Session {
            let grant = try await memory.reserve(bytes)
            let input = try source.frame()
            let fixed = extra + input.bytes
            let targets = try (0..<count).map { _ throws(RenderingError) in
                try RenderingError.checkCancellation()
                let output = try destination.frame()
                let needed = fixed + Int128(count) * output.bytes
                try RenderingError.require(needed <= bytes, .capacity(Int(clamping: needed), limit: Int(bytes)))
                return output.frame
            }
            let session = Session(input: input.frame, outputs: targets, holding: grant, mode: mode, limit: limit)
            try await session.start(processor)
            return session
        }
        do throws(RenderingError) { return try await allocated(estimate) } catch .unmet(.capacity(let required, let allowed)) where allowed == estimate && required > allowed {
            return try await allocated(Int128(required))
        }
    }

    // --- [PROCESSING]

    private actor Session {
        private let queue = DispatchSerialQueue(label: "Imaging.Upscaler", qos: .userInitiated)
        private let schedule: FrameSchedule
        private let input: VTFrameProcessorFrame
        private let outputs: [VTFrameProcessorFrame]
        private let grant: Reservation
        private let mode: Mode
        private var processor: VTFrameProcessor?

        init(input: sending VTFrameProcessorFrame, outputs: sending [VTFrameProcessorFrame], holding grant: Reservation, mode: Mode, limit: Duration) {
            self.input = input
            self.outputs = outputs
            self.grant = grant
            self.mode = mode
            schedule = FrameSchedule(depth: 1, limit: limit, returnsOnCancellation: true)
        }

        isolated deinit { withExtendedLifetime(grant) { processor?.endSession() } }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        nonisolated func start(_ configuration: any VTFrameProcessorConfiguration) async throws(RenderingError) {
            try await schedule.run(on: queue) { [self] () throws(RenderingError) in
                try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try assumeIsolated { session in
                        let processor = VTFrameProcessor()
                        try processor.startSession(configuration: configuration)
                        session.processor = processor
                    }
                }
            }
        }

        nonisolated func enlarge(_ image: CIImage, in region: CGRect, at index: Int, using context: CIContext, space: CGColorSpace?) async throws(RenderingError) {
            try await schedule.run(on: queue) { [self] () throws(RenderingError) in
                try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try assumeIsolated { session in
                        let destination = CIRenderDestination(pixelBuffer: session.input.buffer)
                        destination.store(in: space, alpha: .none)
                        _ = try context.startTask(toRender: image, from: region, to: destination, at: .zero).waitUntilCompleted()
                    }
                }
            }
            try await schedule.value { [self] (answer: @escaping @Sendable (Result<Void, RenderingError>) -> Void) in
                queue.async { [self] in assumeIsolated { session in session.submit(index, answer) } }
            }
        }

        private func submit(_ index: Int, _ answer: @escaping @Sendable (Result<Void, RenderingError>) -> Void) {
            do throws(RenderingError) {
                let processor = try RenderingError.require(processor, or: .unmet(.requiredInput))
                let parameters = try mode.parameters(from: input, to: outputs[index])
                processor.process(parameters: parameters) { @Sendable [self] completed, error in
                    withExtendedLifetime((self, completed)) { answer(error.map { error in .failure(.renderFailed(error as NSError)) } ?? .success(())) }
                }
            } catch { answer(.failure(error)) }
        }

        nonisolated func finish(in space: CGColorSpace?) async throws(RenderingError) -> [CIImage] {
            try await schedule.run(on: queue) { [self] () throws(RenderingError) in
                assumeIsolated { session in
                    session.processor.take()?.endSession()
                    let options: [CIImageOption: Any] = [.colorSpace: space.map { space in space as Any } ?? NSNull()]
                    return session.outputs.map { frame in
                        let image = CIImage(cvPixelBuffer: frame.buffer, options: options)
                        return image.settingAlphaOne(in: image.extent)
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CVPixelBufferCreationAttributes {
    fileprivate func frame() throws(RenderingError) -> (frame: VTFrameProcessorFrame, bytes: Int128) {
        let buffer = try RenderingError.bridging(as: RenderingError.renderFailed) { try CVMutablePixelBuffer(self) }
        var frame: VTFrameProcessorFrame?
        buffer.withUnsafeBuffer { pixels in frame = VTFrameProcessorFrame(buffer: pixels, presentationTimeStamp: .zero) }
        return (try RenderingError.require(frame, or: .unmet(.parameters)), buffer.allocatedBytes)
    }
}
