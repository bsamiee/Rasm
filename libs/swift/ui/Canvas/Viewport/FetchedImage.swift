public import CoreGraphics
internal import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

private struct ImageFetchKey<Request: Equatable & Sendable>: Equatable, Sendable {
    let request: Request
    let scale: CGFloat?
}

private struct ImageFetchResponse<Request: Equatable & Sendable, Failure: Error> {
    let key: ImageFetchKey<Request>
    let phase: FetchedImagePhase<Failure>
    let retained: (key: ImageFetchKey<Request>, image: Image)?

    var ready: (key: ImageFetchKey<Request>, image: Image)? { phase.image.map { (key, $0) } ?? retained }
}

private enum ImageFetchScale {
    case unscaled
    case display(override: CGFloat?)
}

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
    private let held: ((Request, CGFloat?) -> Image?)?
    private let fetch: @Sendable (Request, CGFloat?) async throws(Failure) -> Image
    private let content: (FetchedImagePhase<Failure>) -> Content

    public init(
        request: Request?, retainsPreviousImage: Bool = false, fetch: @escaping @Sendable (Request) async throws(Failure) -> Image, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .unscaled, isSameFamily: nil, fetch: { value, _ throws(Failure) in try await fetch(value) },
            content: { phase in content(phase.asyncImagePhase) })
    }

    public init(
        request: Request?, retainsPreviousImage: Bool = false, isSameFamily: (@Sendable (Request, Request) -> Bool)? = nil, fetch: @escaping @Sendable (Request) async throws(Failure) -> Image,
        @ContentBuilder phaseContent: @escaping (FetchedImagePhase<Failure>) -> Content
    ) {
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .unscaled, isSameFamily: isSameFamily, fetch: { value, _ throws(Failure) in try await fetch(value) },
            content: phaseContent)
    }

    private init(
        request: Request?, retainsPreviousImage: Bool, fetchScale: ImageFetchScale, isSameFamily: (@Sendable (Request, Request) -> Bool)?, held: ((Request, CGFloat?) -> Image?)? = nil,
        fetch: @escaping @Sendable (Request, CGFloat?) async throws(Failure) -> Image, @ContentBuilder content: @escaping (FetchedImagePhase<Failure>) -> Content
    ) {
        self.request = request
        self.retainsPreviousImage = retainsPreviousImage
        self.fetchScale = fetchScale
        self.isSameFamily = isSameFamily
        self.held = held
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
            case (let requested?, let cached):
                (held?(requested.request, requested.scale) ?? cached?.ready.flatMap { acceptsRetainedImage($0.key, for: requested) ? $0.image : nil }).map(FetchedImagePhase.success) ?? .empty
            default: .empty
            }
        let crossfadeAnimation = theme.motion.animation(.micro, policy: max(motionPolicy, .reduced))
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
                    let previous = response?.ready.flatMap { acceptsRetainedImage($0.key, for: requested) ? $0 : nil }
                    let isReadyReplacement = outcome.image != nil && previous.map { $0.key != requested } == true
                    response = ImageFetchResponse(key: requested, phase: outcome, retained: outcome.image == nil ? previous : nil)
                    readyGeneration &+= isReadyReplacement ? 1 : 0
                default: break
                }
            case (false, nil):
                latestToken &+= 1
                response = nil
            default: break
            }
        }
    }

    private func acceptsRetainedImage(_ retained: ImageFetchKey<Request>, for requested: ImageFetchKey<Request>) -> Bool {
        retainsPreviousImage || isSameFamily?(retained.request, requested.request) == true
    }
}

extension FetchedImage where Request == ThumbnailRequest, Failure == RenderingError {
    public init(
        thumbnail: ImageThumbnail, maximumPixelDimension: Int, crop: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            ThumbnailRequest(thumbnail: thumbnail, maximumPixelDimension: maximumPixelDimension, crop: crop, at: index, colorSpace: colorSpace, range: range), scale: scale,
            retainsPreviousImage: retainsPreviousImage, content: content)
    }

    public init(
        thumbnail: ImageThumbnail, bucket: ImagePixelBucket, crop: CGRect? = nil, at index: Int? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder phaseContent: @escaping (FetchedImagePhase<RenderingError>) -> Content
    ) {
        self.init(
            ThumbnailRequest(thumbnail: thumbnail, bucket: bucket, crop: crop, at: index, colorSpace: colorSpace, range: range), scale: scale, retainsPreviousImage: retainsPreviousImage,
            phaseContent: phaseContent)
    }

    public init(
        raster: RasterRevision, maximumPixelDimension: Int, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.init(
            ThumbnailRequest(raster: raster, maximumPixelDimension: maximumPixelDimension, region: region, colorSpace: colorSpace, range: range), scale: scale,
            retainsPreviousImage: retainsPreviousImage, content: content)
    }

    public init(
        raster: RasterRevision, bucket: ImagePixelBucket, region: CGRect? = nil, colorSpace: CGColorSpace? = nil, range: DynamicRangeMode? = nil, scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false, @ContentBuilder phaseContent: @escaping (FetchedImagePhase<RenderingError>) -> Content
    ) {
        self.init(
            ThumbnailRequest(raster: raster, bucket: bucket, region: region, colorSpace: colorSpace, range: range), scale: scale, retainsPreviousImage: retainsPreviousImage, phaseContent: phaseContent
        )
    }

    init(_ request: ThumbnailRequest?, scale: CGFloat?, retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.init(request, scale: scale, retainsPreviousImage: retainsPreviousImage, phaseContent: { phase in content(phase.asyncImagePhase) })
    }

    init(_ request: ThumbnailRequest?, scale: CGFloat?, retainsPreviousImage: Bool = false, @ContentBuilder phaseContent: @escaping (FetchedImagePhase<RenderingError>) -> Content) {
        let validOverride = scale.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.init(
            request: request, retainsPreviousImage: retainsPreviousImage, fetchScale: .display(override: validOverride), isSameFamily: { lhs, rhs in lhs.sourceFamily == rhs.sourceFamily },
            held: { requested, effectiveScale in requested.heldImage(scale: effectiveScale ?? 1) },
            fetch: { requested, effectiveScale throws(RenderingError) in try await requested.image(scale: effectiveScale ?? 1) }, content: phaseContent)
    }
}
