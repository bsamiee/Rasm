internal import Algorithms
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
    let scale: CGFloat
}

public struct FetchedImage<Request: Equatable & Sendable, Failure: Error, Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @State private var ready: (key: ImageFetchKey<Request>, image: Image)?
    @State private var refused: (key: ImageFetchKey<Request>, error: Failure)?
    private let request: Request?
    private let scale: CGFloat?
    private let retains: (Request, Request) -> Bool
    private let held: (Request, CGFloat) -> Image?
    private let fetch: @Sendable (Request, CGFloat) async throws(Failure) -> Image
    private let content: (FetchedImagePhase<Failure>) -> Content

    public init(
        request: Request?, scale: CGFloat? = nil, retainsPreviousImage: Bool = false, isSameFamily: @escaping (Request, Request) -> Bool = { _, _ in false },
        held: @escaping (Request, CGFloat) -> Image? = { _, _ in nil }, fetch: @escaping @Sendable (Request, CGFloat) async throws(Failure) -> Image,
        @ContentBuilder content: @escaping (FetchedImagePhase<Failure>) -> Content
    ) {
        self.request = request
        self.scale = scale
        retains = { shown, wanted in retainsPreviousImage || isSameFamily(shown, wanted) }
        self.held = held
        self.fetch = fetch
        self.content = content
    }

    public var body: some View {
        let pixelsPerPoint = [scale, displayScale].compacted().first { value in value.isFinite && value > 0 } ?? 1
        let key = request.map { wanted in ImageFetchKey(request: wanted, scale: pixelsPerPoint) }
        content(key.map { wanted in phase(of: wanted) } ?? .empty).task(id: key) { await load(key) }
    }

    private func phase(of key: ImageFetchKey<Request>) -> FetchedImagePhase<Failure> {
        switch (ready, refused) {
        case (let shown?, _) where shown.key == key: .success(shown.image)
        case (_, let refusal?) where refusal.key == key: .failure(refusal.error)
        case (let shown, _): (held(key.request, key.scale) ?? shown.flatMap { previous in retains(previous.key.request, key.request) ? previous.image : nil }).map(FetchedImagePhase.success) ?? .empty
        }
    }

    private func load(_ key: ImageFetchKey<Request>?) async {
        switch key {
        case _ where Task.isCancelled: ()
        case nil: (ready, refused) = (nil, nil)
        case let key? where ready?.key != key:
            let outcome = await Result { () async throws(Failure) in try await fetch(key.request, key.scale) }
            switch outcome {
            case _ where Task.isCancelled: ()
            case .success(let image):
                let replaces = ready.map { shown in retains(shown.key.request, key.request) } ?? false
                withAnimation(replaces ? theme.motion.animation(.micro, policy: max(motionPolicy, .reduced)) : nil) { (ready, refused) = ((key, image), nil) }
            case .failure(let error): refused = (key, error)
            }
        case .some: ()
        }
    }
}

extension FetchedImage where Request == ThumbnailRequest, Failure == RenderingError {
    public init(_ request: ThumbnailRequest?, scale: CGFloat? = nil, retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (FetchedImagePhase<RenderingError>) -> Content) {
        self.init(
            request: request, scale: scale, retainsPreviousImage: retainsPreviousImage, isSameFamily: { shown, wanted in shown.sourceFamily == wanted.sourceFamily },
            held: { wanted, scale in wanted.heldPicture?.image(scale: scale) }, fetch: { wanted, scale throws(RenderingError) in try await wanted.picture().image(scale: scale) }, content: content)
    }
}
