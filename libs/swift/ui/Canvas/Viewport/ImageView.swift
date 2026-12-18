internal import AVFoundation
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import OrderedCollections
internal import QuartzCore
public import Rendering
public import SwiftUI
internal import System

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageFetchQuality: CGFloat, CaseIterable, Equatable, Hashable, Sendable {
    case preview = 0.5
    case standard = 1.0
    case high = 1.5
    case full = 2.0
}

public struct ImagePixelBucket: Equatable, Hashable, Sendable {
    public static let minimumBucketDimension = 64

    public let maximumPixelDimension: Int
    public let targetPixelSize: CGSize

    public init(maximumPixelDimension: Int, targetPixelSize: CGSize) {
        let clamped = max(1, maximumPixelDimension)
        self.maximumPixelDimension = clamped
        self.targetPixelSize =
            targetPixelSize.width.isFinite && targetPixelSize.height.isFinite && targetPixelSize.width > 0 && targetPixelSize.height > 0
            ? targetPixelSize : CGSize(width: clamped, height: clamped)
    }

    public static func resolve(
        endpointSize: CGSize, displayScale: CGFloat, naturalPixelSize: CGSize? = nil, maximumAllowedDimension: Int? = nil, quality: ImageFetchQuality = .standard,
        stepMultiplier: CGFloat = sqrt(2.0)
    ) -> Self {
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        let factor = quality.rawValue
        let step = stepMultiplier.isFinite && stepMultiplier > 1 ? stepMultiplier : sqrt(2.0)
        let validEndpoint = endpointSize.width.isFinite && endpointSize.height.isFinite && endpointSize.width > 0 && endpointSize.height > 0
        let rawTarget: CGSize =
            switch validEndpoint {
            case true: CGSize(width: endpointSize.width * scale * factor, height: endpointSize.height * scale * factor)
            case false: CGSize(width: CGFloat(minimumBucketDimension), height: CGFloat(minimumBucketDimension))
            }
        let fittedTarget: CGSize =
            switch naturalPixelSize {
            case let natural? where natural.width.isFinite && natural.height.isFinite && natural.width > 0 && natural.height > 0:
                AVMakeRect(aspectRatio: natural, insideRect: CGRect(origin: .zero, size: rawTarget)).size
            default: rawTarget
            }
        let naturalCap: Int? = naturalPixelSize.flatMap { natural in
            natural.width.isFinite && natural.height.isFinite && natural.width > 0 && natural.height > 0 ? Int(ceil(max(natural.width, natural.height))) : nil
        }
        let ceiling = [naturalCap, maximumAllowedDimension.flatMap { $0 > 0 ? $0 : nil }].compactMap(\.self).min()
        let desiredLongest = max(CGFloat(minimumBucketDimension), max(fittedTarget.width, fittedTarget.height))
        let quantizedRaw: Int =
            switch desiredLongest <= CGFloat(minimumBucketDimension) {
            case true: minimumBucketDimension
            case false:
                {
                    let exponent = ceil(log(desiredLongest / CGFloat(minimumBucketDimension)) / log(step))
                    let bucket = CGFloat(minimumBucketDimension) * pow(step, max(0, exponent))
                    return bucket.isFinite ? max(minimumBucketDimension, Int(ceil(bucket))) : minimumBucketDimension
                }()
            }
        let dimension = ceiling.map { min(quantizedRaw, max(1, $0)) } ?? quantizedRaw
        let aspect: CGFloat =
            switch naturalPixelSize {
            case let natural? where natural.width.isFinite && natural.height.isFinite && natural.width > 0 && natural.height > 0: natural.width / natural.height
            default: fittedTarget.height > 0 ? fittedTarget.width / fittedTarget.height : 1
            }
        let pixelSize: CGSize =
            aspect >= 1
            ? CGSize(width: CGFloat(dimension), height: max(1, (CGFloat(dimension) / aspect).rounded()))
            : CGSize(width: max(1, (CGFloat(dimension) * aspect).rounded()), height: CGFloat(dimension))
        return Self(maximumPixelDimension: dimension, targetPixelSize: pixelSize)
    }
}

private struct FileRevisionKey: Equatable, Hashable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ stat: Stat) {
        device = Int64(stat.deviceID.rawValue)
        inode = UInt64(stat.inode.rawValue)
        size = stat.size
        modifiedSeconds = stat.st_mtim.tv_sec
        modifiedNanoseconds = stat.st_mtim.tv_nsec
        changedSeconds = stat.st_ctim.tv_sec
        changedNanoseconds = stat.st_ctim.tv_nsec
    }
}

private struct NormalizedRectKey: Equatable, Hashable, Sendable {
    let x: UInt64
    let y: UInt64
    let width: UInt64
    let height: UInt64

    init?(_ rect: CGRect?) {
        switch rect {
        case let value? where !value.isNull && value.origin.isFinite && value.size.isFinite && value.width > 0 && value.height > 0:
            let standardized = value.standardized
            x = Double(standardized.origin.x).bitPattern
            y = Double(standardized.origin.y).bitPattern
            width = Double(standardized.size.width).bitPattern
            height = Double(standardized.size.height).bitPattern
        default: return nil
        }
    }
}

public struct ImageSourceFamily: Equatable, Hashable, Sendable {
    private enum SourceIdentity: Equatable, Hashable, Sendable {
        case file(URL, FileRevisionKey?)
        case data(Data)
        case raster(RasterRevision)
    }

    private let source: SourceIdentity
    private let crop: NormalizedRectKey?
    private let frameIndex: Int?
    private let colorProfile: String?
    private let dynamicRange: DynamicRangeMode?

    fileprivate init(thumbnail: ImageThumbnail, version: Stat?, crop: CGRect?, index: Int?, colorProfile: String?, range: DynamicRangeMode?) {
        source =
            switch thumbnail {
            case .file(let url): .file(url, version.map(FileRevisionKey.init))
            case .data(let data): .data(data)
            }
        self.crop = NormalizedRectKey(crop)
        self.frameIndex = index
        self.colorProfile = colorProfile
        self.dynamicRange = range
    }

    fileprivate init(raster: RasterRevision, region: CGRect?, colorProfile: String?, range: DynamicRangeMode?) {
        source = .raster(raster)
        self.crop = NormalizedRectKey(region)
        self.frameIndex = nil
        self.colorProfile = colorProfile ?? (raster.colorSpace?.name as String?)
        self.dynamicRange = range
    }
}

private struct DecodedImageCacheKey: Equatable, Hashable, Sendable {
    let family: ImageSourceFamily
    let maximumPixelDimension: Int
}

private struct DecodedImagePayload: Sendable {
    let cgImage: CGImage
    let dynamicRange: Image.DynamicRange?
}

public struct ThumbnailRequest: Equatable, Sendable {
    fileprivate enum Source: Equatable, Sendable {
        case encoded(ImageThumbnail, Stat?, crop: CGRect?, index: Int?, colorProfile: String?, range: DynamicRangeMode?)
        case raster(RasterRevision, region: CGRect?, colorProfile: String?, range: DynamicRangeMode?)
    }

    fileprivate let source: Source
    public let maximumPixelDimension: Int
    public let sourceFamily: ImageSourceFamily

    public init(
        thumbnail: ImageThumbnail, maximumPixelDimension: Int, crop: CGRect? = nil, at index: Int? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil
    ) {
        let version = thumbnail.fileVersion
        let dimension = max(1, maximumPixelDimension)
        source = .encoded(thumbnail, version, crop: crop, index: index, colorProfile: colorProfile, range: range)
        self.maximumPixelDimension = dimension
        sourceFamily = ImageSourceFamily(thumbnail: thumbnail, version: version, crop: crop, index: index, colorProfile: colorProfile, range: range)
    }

    public init(thumbnail: ImageThumbnail, bucket: ImagePixelBucket, crop: CGRect? = nil, at index: Int? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil) {
        self.init(thumbnail: thumbnail, maximumPixelDimension: bucket.maximumPixelDimension, crop: crop, at: index, colorProfile: colorProfile, range: range)
    }

    public init(raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil) {
        let dimension = max(1, maximumPixelDimension)
        source = .raster(raster, region: region, colorProfile: colorProfile, range: range)
        self.maximumPixelDimension = dimension
        sourceFamily = ImageSourceFamily(raster: raster, region: region, colorProfile: colorProfile, range: range)
    }

    public init(raster: RasterRevision, bucket: ImagePixelBucket, region: CGRect? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil) {
        self.init(raster: raster, maximumPixelDimension: bucket.maximumPixelDimension, region: region, colorProfile: colorProfile, range: range)
    }

    fileprivate var cacheKey: DecodedImageCacheKey { DecodedImageCacheKey(family: sourceFamily, maximumPixelDimension: maximumPixelDimension) }

    func image(scale: CGFloat) async throws(RenderingError) -> Image {
        let payload = try await DecodedImageCoalescer.shared.load(for: self)
        return Image(decorative: payload.cgImage, scale: scale).allowedDynamicRange(payload.dynamicRange)
    }
}

public enum FetchedImagePhase<Failure: Error>: ~Sendable {
    case empty
    case success(Image)
    case failure(Failure)

    public var image: Image? {
        switch self {
        case .success(let image): image
        case .empty, .failure: nil
        }
    }

    public var error: Failure? {
        switch self {
        case .failure(let error): error
        case .empty, .success: nil
        }
    }

    public var asyncImagePhase: AsyncImagePhase {
        switch self {
        case .empty: .empty
        case .success(let image): .success(image)
        case .failure(let error): .failure(error)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private actor DecodedImageCoalescer {
    private struct InFlight {
        let task: Task<Result<DecodedImagePayload, RenderingError>, Never>
        var waiters: Set<UUID>
    }

    static let shared = DecodedImageCoalescer(capacity: 64)

    private let capacity: Int
    private var cache: OrderedDictionary<DecodedImageCacheKey, DecodedImagePayload> = [:]
    private var inFlight: [DecodedImageCacheKey: InFlight] = [:]

    init(capacity: Int) { self.capacity = max(1, capacity) }

    func load(for request: ThumbnailRequest) async throws(RenderingError) -> DecodedImagePayload {
        try RenderingError.checkCancellation()
        let key = request.cacheKey
        switch touchCached(key) {
        case let cached?: return cached
        case nil: ()
        }
        let waiterID = UUID()
        let sharedTask = registerWaiter(waiterID, for: key, request: request)
        let outcome: Result<DecodedImagePayload, RenderingError> = await withTaskCancellationHandler {
            await sharedTask.value
        } onCancel: {
            Task<Void, Never> { await self.cancelWaiter(waiterID, for: key) }
        }
        removeWaiter(waiterID, for: key)
        try RenderingError.checkCancellation()
        return try outcome.get()
    }

    private func touchCached(_ key: DecodedImageCacheKey) -> DecodedImagePayload? {
        switch cache.removeValue(forKey: key) {
        case let payload?:
            cache[key] = payload
            return payload
        case nil: return nil
        }
    }

    private func storeCached(_ payload: DecodedImagePayload, for key: DecodedImageCacheKey) {
        cache[key] = payload
        let overflow = max(0, cache.count - capacity)
        (0..<overflow).forEach { _ in _ = cache.removeFirst() }
    }

    private func registerWaiter(_ waiterID: UUID, for key: DecodedImageCacheKey, request: ThumbnailRequest) -> Task<Result<DecodedImagePayload, RenderingError>, Never> {
        switch inFlight[key] {
        case var active?:
            active.waiters.insert(waiterID)
            inFlight[key] = active
            return active.task
        case nil:
            let task = Task<Result<DecodedImagePayload, RenderingError>, Never> {
                let result = await Result { () async throws(RenderingError) in try await Self.decode(request) }
                self.finishDecode(key: key, result: result)
                return result
            }
            inFlight[key] = InFlight(task: task, waiters: [waiterID])
            return task
        }
    }

    private func removeWaiter(_ waiterID: UUID, for key: DecodedImageCacheKey) {
        switch inFlight[key] {
        case var active?:
            active.waiters.remove(waiterID)
            inFlight[key] = active.waiters.isEmpty ? nil : active
        case nil: ()
        }
    }

    private func cancelWaiter(_ waiterID: UUID, for key: DecodedImageCacheKey) {
        switch inFlight[key] {
        case var active?:
            active.waiters.remove(waiterID)
            switch active.waiters.isEmpty {
            case true:
                active.task.cancel()
                inFlight.removeValue(forKey: key)
            case false: inFlight[key] = active
            }
        case nil: ()
        }
    }

    private func finishDecode(key: DecodedImageCacheKey, result: Result<DecodedImagePayload, RenderingError>) {
        inFlight.removeValue(forKey: key)
        switch result {
        case .success(let payload): storeCached(payload, for: key)
        case .failure: ()
        }
    }

    private static func decode(_ request: ThumbnailRequest) async throws(RenderingError) -> DecodedImagePayload {
        try RenderingError.checkCancellation()
        let pixels: CGImage =
            switch request.source {
            case .encoded(let thumbnail, let version, let crop, let index, _, let range):
                switch (try await thumbnail.decode(maximumPixelDimension: request.maximumPixelDimension, at: index, range: range), thumbnail.fileVersion) {
                case (let decoded, version):
                    switch crop {
                    case let cropRect? where !cropRect.isEmpty && cropRect.origin.isFinite && cropRect.size.isFinite:
                        {
                            let bounds = CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height)
                            let target = cropRect.standardized.integral.intersection(bounds)
                            return target.isEmpty ? decoded : (decoded.cropping(to: target) ?? decoded)
                        }()
                    default: decoded
                    }
                default: throw RenderingError(.cancelled)
                }
            case .raster(let revision, let region, _, _):
                try await revision.preview(maximumPixelDimension: request.maximumPixelDimension, in: region)
            }
        try RenderingError.checkCancellation()
        let dynamicRange: Image.DynamicRange? =
            switch request.source {
            case .encoded(_, _, _, _, _, let range?), .raster(_, _, _, let range?): range.isExtended ? .high : .standard
            default: pixels.contentHeadroom > 1 ? .high : nil
            }
        return DecodedImagePayload(cgImage: pixels, dynamicRange: dynamicRange)
    }
}

private struct ImageFetchKey<Request: Equatable & Sendable>: Equatable, Sendable {
    let request: Request
    let scale: CGFloat?
}

private struct ImageFetchResponse<Request: Equatable & Sendable, Failure: Error> {
    let key: ImageFetchKey<Request>
    let phase: FetchedImagePhase<Failure>
    let lastImage: Image?
    let lastKey: ImageFetchKey<Request>?
}

private enum ImageFetchScale {
    case unscaled
    case display(override: CGFloat?)
}

private struct ImageLayoutPolicy: Equatable {
    let aspectRatio: CGFloat
    let scaleRange: ClosedRange<CGFloat>
    let nearestSamplingMinimumZoom: CGFloat
    let pixelGridMinimumZoom: CGFloat
}

private struct ImageGeometry: Equatable {
    let policy: ImageLayoutPolicy
    let size: CGSize
    let displayScale: CGFloat
    let imageBounds: CGRect

    init(policy: ImageLayoutPolicy, size: CGSize, displayScale: CGFloat) {
        self.policy = policy
        self.size = size
        self.displayScale = displayScale
        let view = CGRect(origin: .zero, size: size)
        let fitted = size.isFinite && !view.isEmpty ? AVMakeRect(aspectRatio: CGSize(width: policy.aspectRatio, height: 1), insideRect: view).size : .zero
        imageBounds = CGRect(origin: .zero, size: fitted.isFinite ? fitted : .zero)
    }
}

private struct ImageLayoutInput: Equatable {
    let geometry: ImageGeometry
    let requestedScale: CGFloat?
    let viewportScale: CGFloat
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FetchedImage<Request: Equatable & Sendable, Failure: Error, Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @State private var response: ImageFetchResponse<Request, Failure>?
    @State private var latestToken: UInt64 = 0
    @State private var readyGeneration: UInt64 = 0
    private let request: Request?
    private let retainsPreviousImage: Bool
    private let fetchScale: ImageFetchScale
    private let isSameFamily: (@Sendable (Request, Request) -> Bool)?
    private let fetch: @Sendable (Request, CGFloat?) async throws(Failure) -> Image
    private let content: (FetchedImagePhase<Failure>) -> Content

    public init(
        request: Request?, retainsPreviousImage: Bool = false, fetch: @escaping @Sendable (Request) async throws(Failure) -> Image, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .unscaled, isSameFamily: nil,
            fetch: { value, _ throws(Failure) in try await fetch(value) }, content: { phase in content(phase.asyncImagePhase) })
    }

    public init(
        request: Request?, retainsPreviousImage: Bool = false, isSameFamily: (@Sendable (Request, Request) -> Bool)? = nil, fetch: @escaping @Sendable (Request) async throws(Failure) -> Image,
        @ContentBuilder phaseContent: @escaping (FetchedImagePhase<Failure>) -> Content
    ) {
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .unscaled, isSameFamily: isSameFamily,
            fetch: { value, _ throws(Failure) in try await fetch(value) }, content: phaseContent)
    }

    private init(
        request: Request?, retainsPreviousImage: Bool, fetchScale: ImageFetchScale, isSameFamily: (@Sendable (Request, Request) -> Bool)?,
        fetch: @escaping @Sendable (Request, CGFloat?) async throws(Failure) -> Image, @ContentBuilder content: @escaping (FetchedImagePhase<Failure>) -> Content
    ) {
        self.request = request
        self.retainsPreviousImage = retainsPreviousImage
        self.fetchScale = fetchScale
        self.isSameFamily = isSameFamily
        self.fetch = fetch
        self.content = content
    }

    public var body: some View {
        let scale: CGFloat? =
            switch fetchScale {
            case .unscaled: nil
            case .display(let override): override ?? (displayScale.isFinite && displayScale > 0 ? displayScale : 1)
            }
        let key = request.map { ImageFetchKey(request: $0, scale: scale) }
        let phase: FetchedImagePhase<Failure> =
            switch (key, response) {
            case (let requested?, let cached?) where requested == cached.key: cached.phase
            case (let requested?, let cached?) where retainsReadyImage(for: requested, from: cached): cached.lastImage.map(FetchedImagePhase.success) ?? .empty
            default: .empty
            }
        let crossfadeAnimation: Animation? = motionPolicy.permitsCrossfade ? theme.motion.reducedCrossfadeAnimation : nil
        return content(phase).animation(crossfadeAnimation, value: readyGeneration).task(id: key) {
            switch (Task.isCancelled, key) {
            case (false, let requested?) where response?.key != requested || response?.phase.image == nil:
                latestToken &+= 1
                let token = latestToken
                let result = await Result { () async throws(Failure) in try await fetch(requested.request, requested.scale) }
                let outcome: FetchedImagePhase<Failure> =
                    switch result {
                    case .success(let image): .success(image)
                    case .failure(let error): .failure(error)
                    }
                switch (Task.isCancelled, latestToken == token) {
                case (false, true):
                    let hadPreviousReady = response?.lastImage != nil
                    let isReadyReplacement = hadPreviousReady && outcome.image != nil && response?.key != requested
                    let nextLastImage = outcome.image ?? (retainsPreviousImage ? response?.lastImage : nil)
                    let nextLastKey = outcome.image != nil ? requested : (retainsPreviousImage ? response?.lastKey : nil)
                    response = ImageFetchResponse(key: requested, phase: outcome, lastImage: nextLastImage, lastKey: nextLastKey)
                    switch isReadyReplacement {
                    case true: readyGeneration &+= 1
                    case false: ()
                    }
                default: break
                }
            case (false, nil):
                latestToken &+= 1
                response = nil
            default: break
            }
        }
    }

    private func retainsReadyImage(for requested: ImageFetchKey<Request>, from cached: ImageFetchResponse<Request, Failure>) -> Bool {
        let inFamily = cached.lastKey.map { previous in isSameFamily?(previous.request, requested.request) ?? false } ?? false
        return cached.lastImage != nil && (retainsPreviousImage || inFamily)
    }
}

extension FetchedImage where Request == ThumbnailRequest, Failure == RenderingError {
    public init(
        thumbnail: ImageThumbnail, maximumPixelDimension: Int, crop: CGRect? = nil, at index: Int? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            ThumbnailRequest(thumbnail: thumbnail, maximumPixelDimension: maximumPixelDimension, crop: crop, at: index, colorProfile: colorProfile, range: range), scale: scale,
            retainsPreviousImage: retainsPreviousImage, content: content)
    }

    public init(
        thumbnail: ImageThumbnail, bucket: ImagePixelBucket, crop: CGRect? = nil, at index: Int? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder phaseContent: @escaping (FetchedImagePhase<RenderingError>) -> Content
    ) {
        self.init(
            ThumbnailRequest(thumbnail: thumbnail, bucket: bucket, crop: crop, at: index, colorProfile: colorProfile, range: range), scale: scale, retainsPreviousImage: retainsPreviousImage,
            phaseContent: phaseContent)
    }

    public init(
        raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            ThumbnailRequest(raster: raster, maximumPixelDimension: maximumPixelDimension, region: region, colorProfile: colorProfile, range: range), scale: scale,
            retainsPreviousImage: retainsPreviousImage, content: content)
    }

    public init(
        raster: RasterRevision, bucket: ImagePixelBucket, region: CGRect? = nil, colorProfile: String? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder phaseContent: @escaping (FetchedImagePhase<RenderingError>) -> Content
    ) {
        self.init(
            ThumbnailRequest(raster: raster, bucket: bucket, region: region, colorProfile: colorProfile, range: range), scale: scale, retainsPreviousImage: retainsPreviousImage,
            phaseContent: phaseContent)
    }

    init(_ request: ThumbnailRequest?, scale: CGFloat?, retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.init(request, scale: scale, retainsPreviousImage: retainsPreviousImage, phaseContent: { phase in content(phase.asyncImagePhase) })
    }

    init(_ request: ThumbnailRequest?, scale: CGFloat?, retainsPreviousImage: Bool = false, @ContentBuilder phaseContent: @escaping (FetchedImagePhase<RenderingError>) -> Content) {
        let validOverride = scale.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .display(override: validOverride),
            isSameFamily: { lhs, rhs in lhs.sourceFamily == rhs.sourceFamily },
            fetch: { requested, effectiveScale throws(RenderingError) in try await requested.image(scale: effectiveScale ?? 1) }, content: phaseContent)
    }
}

public struct ZoomableImage: View {
    private enum Source {
        case display(Image)
        case raster(RasterRevision, maximumPixelDimension: Int)
    }

    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @FocusState private var focused: Bool
    @Binding private var scale: CGFloat
    @State private var viewport: CanvasViewport
    @State private var appliedGeometry: ImageGeometry?
    private enum ZoomTarget {
        case fit
        case scale
    }

    @State private var zoom: (spring: LogZoomSpring, startedAt: TimeInterval, fits: ZoomTarget)?

    private let source: Source
    private let layoutPolicy: ImageLayoutPolicy
    private let pixelSize: CGSize?
    private let showsPixelGrid: Bool
    private let requestedPixelGrid: CanvasGridPolicy?
    private let shortcuts: CanvasZoomShortcuts
    private let requestedStepFactor: CGFloat?
    private let requestedDoubleClickScale: CGFloat?

    public init?(
        _ image: Image, aspectRatio: CGFloat, scale: Binding<CGFloat>, scaleRange: ClosedRange<CGFloat> = CanvasStyle.Image.standard.scaleRange,
        nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom, pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom, pixelSize: CGSize? = nil,
        stepFactor: CGFloat? = nil, doubleClickScale: CGFloat? = nil, showsPixelGrid: Bool = true, pixelGrid: CanvasGridPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init()
    ) {
        self.init(
            source: .display(image), aspectRatio: aspectRatio, scale: scale, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom,
            pixelSize: pixelSize, stepFactor: stepFactor, doubleClickScale: doubleClickScale, showsPixelGrid: showsPixelGrid, pixelGrid: pixelGrid, shortcuts: shortcuts)
    }

    public init?(
        _ raster: RasterRevision, scale: Binding<CGFloat>, maximumPreviewPixelDimension: Int = RasterCache.Configuration.standard.maxEditBakeDimension,
        scaleRange: ClosedRange<CGFloat> = CanvasStyle.Image.standard.scaleRange, nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom, stepFactor: CGFloat? = nil, doubleClickScale: CGFloat? = nil, showsPixelGrid: Bool = true,
        pixelGrid: CanvasGridPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init()
    ) {
        switch maximumPreviewPixelDimension {
        case 1...:
            self.init(
                source: .raster(raster, maximumPixelDimension: maximumPreviewPixelDimension), aspectRatio: raster.bounds.width / raster.bounds.height, scale: scale, scaleRange: scaleRange,
                nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom, pixelSize: raster.bounds.size, stepFactor: stepFactor,
                doubleClickScale: doubleClickScale, showsPixelGrid: showsPixelGrid, pixelGrid: pixelGrid, shortcuts: shortcuts)
        default: return nil
        }
    }

    private init?(
        source: Source, aspectRatio: CGFloat, scale: Binding<CGFloat>, scaleRange: ClosedRange<CGFloat>, nearestSamplingMinimumZoom: CGFloat, pixelGridMinimumZoom: CGFloat, pixelSize: CGSize?,
        stepFactor: CGFloat?, doubleClickScale: CGFloat?, showsPixelGrid: Bool, pixelGrid: CanvasGridPolicy?, shortcuts: CanvasZoomShortcuts
    ) {
        let initialScale = scale.wrappedValue.isFinite ? scale.wrappedValue : 1
        let initialViewport = CanvasViewport(
            scale: initialScale, followsFit: initialScale == 1, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom)
        let validStep = stepFactor.map { factor in factor.isFinite && factor > 1 } ?? true
        let validDoubleClick = doubleClickScale.map { factor in factor.isFinite && factor > 1 } ?? true
        switch initialViewport {
        case let initial? where aspectRatio.isFinite && aspectRatio > 0 && validStep && validDoubleClick:
            self.source = source
            layoutPolicy = ImageLayoutPolicy(aspectRatio: aspectRatio, scaleRange: scaleRange, nearestSamplingMinimumZoom: nearestSamplingMinimumZoom, pixelGridMinimumZoom: pixelGridMinimumZoom)
            self.pixelSize = pixelSize.flatMap { $0.isPositiveFinite ? $0 : nil }
            self.showsPixelGrid = showsPixelGrid
            requestedPixelGrid = pixelGrid
            self.shortcuts = shortcuts
            requestedStepFactor = stepFactor
            requestedDoubleClickScale = doubleClickScale
            _scale = scale
            _viewport = State(initialValue: initial)
        default: return nil
        }
    }

    private var stepFactor: CGFloat { requestedStepFactor ?? canvasStyle.image.stepFactor }

    private var doubleClickScale: CGFloat { requestedDoubleClickScale ?? canvasStyle.image.doubleClickScale }

    private var pixelGrid: CanvasGridPolicy? { showsPixelGrid ? requestedPixelGrid ?? canvasStyle.image.pixelGrid : nil }

    private var fitsScale: CGFloat { min(viewport.scaleRange.upperBound, max(1, viewport.scaleRange.lowerBound)) }

    private var fit: CanvasFit { CanvasFit(maximumScale: fitsScale) }

    private var imageBounds: CGRect { appliedGeometry?.imageBounds ?? .zero }

    private var isZoomedIn: Bool { viewport.scale > fitsScale * canvasStyle.image.zoomedInTolerance }

    private var animates: Bool { motionPolicy == .system && !renderActivity.isPaused && isEnabled }

    public var body: some View {
        let geometry = ImageGeometry(policy: layoutPolicy, size: viewport.viewportSize, displayScale: viewport.backingScale)
        let input = ImageLayoutInput(geometry: geometry, requestedScale: scale.isFinite ? scale : nil, viewportScale: viewport.scale)
        let schedule: AnimationTimelineSchedule = .animation(minimumInterval: renderActivity.frameInterval, paused: zoom == nil || !animates)
        let canvas = TimelineView(schedule) { timeline in
            InfiniteCanvas(
                viewport: Binding(get: { viewport }, set: receiveCanvasViewport), contentBounds: imageBounds, fit: fit, rubberBand: .standard,
                onNavigation: {
                    focused = true
                    zoom = nil
                }, background: { _ in Color.clear }, content: imageContent
            ).onChange(of: timeline.date) { _, _ in advanceZoom(at: CACurrentMediaTime()) }
        }
        let navigation = canvas.focusable(isEnabled).focused($focused).pointerStyle(isEnabled && !suppressesPointerHover ? (isZoomedIn ? .zoomOut : .zoomIn) : nil).onTapGesture(
            count: 2, coordinateSpace: .local
        ) { location in
            switch location {
            case let anchor where isEnabled && anchor.isFinite:
                focused = true
                animateZoom(to: isZoomedIn ? fitsScale : doubleClickScale, at: anchor, fits: isZoomedIn ? .fit : .scale)
            default: break
            }
        }
        let keyboard = navigation.commands(LocalizedStringResource("Image", bundle: .module)) {
            let actions = focused ? CanvasZoomAction.allCases.filter { shortcuts.window[$0] != nil } : []
            actions.map { action in
                let controls = action.controls
                return Command(controls.id, controls.title, systemImage: controls.symbol, shortcut: shortcuts.window[action], isEnabled: canPerform(action)) { perform(action) }
            }
        }.onKeyPress { event in
            switch shortcuts.action(for: event) {
            case let action? where canPerform(action):
                perform(action)
                return .handled
            default: return .ignored
            }
        }
        return keyboard.accessibilityValue(Text(Double(viewport.scale), format: .percent)).accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: perform(.zoomIn)
            case .decrement: perform(.zoomOut)
            @unknown default: break
            }
        }.accessibilityAction(named: Text("Zoom to Fit", bundle: .module)) { perform(.fit) }.onChange(of: input, initial: true, reconcile).onChange(of: animates) { _, animated in
            switch (isEnabled, animated, zoom.take()) {
            case (true, false, let active?): applyZoom(active.spring.targetScale, at: active.spring.anchor, fits: active.fits)
            case (true, true, let active?): zoom = active
            default: break
            }
        }.onDisappear { zoom = nil }
    }

    @ViewBuilder private func imageContent(_ active: CanvasViewport) -> some View {
        let pixelScale = pixelSize.map { size in active.scale * imageBounds.width / size.width } ?? active.scale
        let interpolation: Image.Interpolation = pixelScale * active.backingScale >= active.nearestSamplingMinimumZoom ? .none : .high
        switch source {
        case .display(let image): image.interpolation(interpolation).resizable().canvasPlacement(.bounds(imageBounds))
        case .raster(let revision, let maximum):
            let baseBucket = ImagePixelBucket.resolve(
                endpointSize: imageBounds.size, displayScale: active.backingScale, naturalPixelSize: revision.bounds.size, maximumAllowedDimension: maximum, quality: .standard)
            let detail = zoom == nil ? rasterDetail(for: revision, maximum: maximum, viewport: active) : nil
            FetchedImage(raster: revision, maximumPixelDimension: baseBucket.maximumPixelDimension, scale: 1, retainsPreviousImage: true) { base in
                let request = detail.map { ThumbnailRequest(raster: revision, maximumPixelDimension: maximum, region: $0.region) }
                FetchedImage(request, scale: 1, retainsPreviousImage: true) { (detailPhase: FetchedImagePhase<RenderingError>) in
                    let image = detailPhase.image ?? base.image
                    let placement = detailPhase.image == nil ? imageBounds : detail?.placement ?? imageBounds
                    image?.interpolation(interpolation).resizable().frame(width: placement.width * active.scale, height: placement.height * active.scale).position(
                        x: (placement.midX - imageBounds.minX) * active.scale, y: (placement.midY - imageBounds.minY) * active.scale
                    ).frame(width: imageBounds.width * active.scale, height: imageBounds.height * active.scale).environment(\.layoutDirection, .leftToRight)
                }
            }.canvasPlacement(.bounds(imageBounds))
        }
        switch pixelScale {
        case active.pixelGridMinimumZoom... where pixelScale.isFinite:
            let pixels = CanvasViewport(scale: pixelScale, backingScale: active.backingScale, scaleRange: pixelScale...pixelScale, pixelGridMinimumZoom: active.pixelGridMinimumZoom)
            pixels.flatMap { viewport in pixelGrid.map { CanvasDotGrid(viewport: viewport, policy: $0).canvasPlacement(.bounds(imageBounds)) } }
        default: EmptyView()
        }
    }

    private func rasterDetail(for revision: RasterRevision, maximum: Int, viewport: CanvasViewport) -> (region: CGRect, placement: CGRect)? {
        let visible = viewport.bounds.applying(viewport.viewportToWorld).intersection(imageBounds)
        let source = revision.bounds
        let previewPixels = CGFloat(maximum)
        switch visible {
        case let bounds where !bounds.isEmpty && max(source.width, source.height) > previewPixels && max(imageBounds.width, imageBounds.height) * viewport.effectiveBackingScale > previewPixels:
            let xDensity = source.width / imageBounds.width
            let yDensity = source.height / imageBounds.height
            let grid = CGFloat(RasterSnapshot.tileDimension)
            let left = floor((bounds.minX - imageBounds.minX) * xDensity / grid) * grid
            let right = ceil((bounds.maxX - imageBounds.minX) * xDensity / grid) * grid
            let top = floor((bounds.minY - imageBounds.minY) * yDensity / grid) * grid
            let bottom = ceil((bounds.maxY - imageBounds.minY) * yDensity / grid) * grid
            let region = CGRect(x: source.minX + left, y: source.maxY - bottom, width: right - left, height: bottom - top).intersection(source)
            return switch region {
            case let region where !region.isEmpty && region != source:
                (
                    region,
                    CGRect(
                        x: imageBounds.minX + (region.minX - source.minX) / xDensity, y: imageBounds.minY + (source.maxY - region.maxY) / yDensity, width: region.width / xDensity,
                        height: region.height / yDensity)
                )
            default: nil
            }
        default: return nil
        }
    }

    private func reconcile(_ previous: ImageLayoutInput, _ next: ImageLayoutInput) {
        let externalRequest = next.requestedScale != previous.requestedScale && next.requestedScale != next.viewportScale
        let layoutChanged = appliedGeometry != next.geometry
        let configured = layoutChanged ? viewport(in: next.geometry, replacing: imageBounds) : viewport
        let request = externalRequest ? next.requestedScale : nil
        switch appliedGeometry == next.geometry && request == nil ? nil : next.geometry {
        case let updated?:
            appliedGeometry = updated
            zoom = nil
        case nil: break
        }
        let nextViewport = request.map { configured.transformed(to: $0, anchoredAt: configured.center).constrained(to: next.geometry.imageBounds) } ?? configured
        switch viewport == nextViewport ? nil : nextViewport {
        case let updated?: viewport = updated
        case nil: break
        }
        switch scale == nextViewport.scale ? nil : nextViewport.scale {
        case let updated?: scale = updated
        case nil: break
        }
    }

    private func receiveCanvasViewport(_ proposed: CanvasViewport) {
        switch proposed {
        case let resized where resized.viewportSize != viewport.viewportSize || resized.backingScale != viewport.backingScale:
            let geometry = ImageGeometry(policy: layoutPolicy, size: resized.viewportSize, displayScale: resized.backingScale)
            let next = viewport(in: geometry, replacing: imageBounds)
            appliedGeometry = geometry
            viewport = next
            zoom = nil
        default: viewport = proposed
        }
    }

    private func viewport(in geometry: ImageGeometry, replacing oldBounds: CGRect) -> CanvasViewport {
        let policy = geometry.policy
        let nextBounds = geometry.imageBounds
        let oldCenter = viewport.center.applying(viewport.viewportToWorld)
        let configured =
            CanvasViewport(
                offset: viewport.offset, scale: viewport.scale, rotation: viewport.rotation, backingScale: geometry.displayScale, followsFit: viewport.followsFit, viewportSize: geometry.size,
                scaleRange: policy.scaleRange, nearestSamplingMinimumZoom: policy.nearestSamplingMinimumZoom, pixelGridMinimumZoom: policy.pixelGridMinimumZoom) ?? viewport
        let fit = CanvasFit(maximumScale: min(configured.scaleRange.upperBound, max(1, configured.scaleRange.lowerBound)))
        switch nextBounds {
        case let bounds where bounds.isEmpty: return configured
        case let bounds where configured.followsFit: return configured.fitted(to: bounds, policy: fit) ?? configured
        case let bounds:
            let anchor = oldBounds.isEmpty ? CGPoint(x: bounds.midX, y: bounds.midY) : CGPoint(x: oldCenter.x * (bounds.width / oldBounds.width), y: oldCenter.y * (bounds.height / oldBounds.height))
            return (configured.placing(anchor, at: configured.center, scale: configured.scale, rotation: configured.rotation, followsFit: false) ?? configured).constrained(to: bounds)
        }
    }

    private func projected(_ action: CanvasZoomAction) -> CanvasViewport { action.applying(to: viewport, content: imageBounds, fit: fit, step: stepFactor) }

    private func canPerform(_ action: CanvasZoomAction) -> Bool { isEnabled && !imageBounds.isEmpty && projected(action) != viewport }

    private func perform(_ action: CanvasZoomAction) {
        let target = projected(action)
        switch action {
        case _ where !isEnabled || imageBounds.isEmpty || target == viewport: break
        case .zoomIn, .zoomOut: animateZoom(to: target.scale, at: viewport.center)
        case .fit: animateZoom(to: target.scale, at: viewport.center, fits: .fit)
        case .resetRotation:
            zoom = nil
            viewport = target
        }
    }

    private func animateZoom(to requested: CGFloat, at anchor: CGPoint, fits: ZoomTarget = .scale) {
        let now = CACurrentMediaTime()
        let inheritedVelocity: Double =
            switch zoom {
            case let active?: active.spring.logVelocity(at: max(0, now - active.startedAt))
            case nil: 0
            }
        let target = min(viewport.scaleRange.upperBound, max(viewport.scaleRange.lowerBound, requested))
        switch animates ? LogZoomSpring(startScale: viewport.scale, targetScale: target, anchor: anchor, initialLogVelocity: inheritedVelocity, spring: theme.motion.snappy) : nil {
        case let spring? where spring.settlingDuration > 0: zoom = (spring, now, fits)
        default:
            zoom = nil
            applyZoom(target, at: anchor, fits: fits)
        }
    }

    private func advanceZoom(at time: TimeInterval) {
        switch zoom {
        case let active?:
            let elapsed = max(0, time - active.startedAt)
            let settled = active.spring.isSettled(at: elapsed)
            applyZoom(active.spring.scale(at: elapsed), at: active.spring.anchor, fits: settled ? active.fits : .scale)
            zoom = settled ? nil : active
        case nil: break
        }
    }

    private func applyZoom(_ target: CGFloat, at anchor: CGPoint, fits: ZoomTarget = .scale) {
        viewport =
            switch fits {
            case .fit: projected(.fit)
            case .scale: viewport.transformed(to: target, anchoredAt: anchor).constrained(to: imageBounds)
            }
    }
}
