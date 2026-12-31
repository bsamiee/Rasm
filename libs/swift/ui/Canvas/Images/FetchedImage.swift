internal import Algorithms
public import CoreGraphics
internal import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct FetchedImage<Request: Equatable & Sendable, Failure: Error, Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    @State private var answer: (key: ImageFetchKey<Request>, outcome: Result<Image, Failure>, shown: (request: Request, image: Image)?)?

    private let request: Request?
    private let scale: CGFloat?
    private let retains: (Request, Request) -> Bool
    private let held: (Request, CGFloat) -> Image?
    private let fetch: @Sendable (Request, CGFloat) async throws(Failure) -> Image
    private let content: (Result<Image, Failure>?) -> Content

    public init(
        request: Request?, scale: CGFloat? = nil, retains: @escaping (_ shown: Request, _ wanted: Request) -> Bool = { _, _ in false }, held: @escaping (Request, CGFloat) -> Image? = { _, _ in nil },
        fetch: @escaping @Sendable (Request, CGFloat) async throws(Failure) -> Image, @ContentBuilder content: @escaping (Result<Image, Failure>?) -> Content
    ) {
        self.request = request
        self.scale = scale
        self.retains = retains
        self.held = held
        self.fetch = fetch
        self.content = content
    }

    public var body: some View {
        let pixelsPerPoint = [scale, displayScale].compacted().first { value in value.isFinite && value > 0 } ?? 1
        let key = request.map { wanted in ImageFetchKey(request: wanted, scale: pixelsPerPoint) }
        content(key.flatMap { wanted in phase(of: wanted) }).task(id: key) { await load(key) }
    }

    private func retained(for request: Request) -> Image? { answer?.shown.flatMap { shown in retains(shown.request, request) ? shown.image : nil } }

    private func phase(of key: ImageFetchKey<Request>) -> Result<Image, Failure>? {
        answer.flatMap { held in held.key == key ? held.outcome : nil } ?? (held(key.request, key.scale) ?? retained(for: key.request)).map(Result.success)
    }

    private func load(_ key: ImageFetchKey<Request>?) async {
        switch (key, answer) {
        case _ where Task.isCancelled: ()
        case (nil, _): answer = nil
        case (let key?, (let held, .success, _)?) where held == key: ()
        case (let key?, let previous):
            switch await Result(catching: { () async throws(Failure) in try await fetch(key.request, key.scale) }) {
            case _ where Task.isCancelled: ()
            case .success(let image):
                let fade = retained(for: key.request).flatMap { _ in theme.motion.animation(.micro, policy: max(motionPolicy, .reduced)) }
                withAnimation(fade) { answer = (key, .success(image), (key.request, image)) }
            case .failure(let error): answer = (key, .failure(error), previous?.shown)
            }
        }
    }
}

extension FetchedImage where Request == ThumbnailRequest, Failure == RenderingError {
    public init(_ request: ThumbnailRequest?, scale: CGFloat? = nil, retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (Result<Image, RenderingError>?) -> Content) {
        self.init(
            request: request, scale: scale,
            retains: { shown, wanted in
                let (previous, next) = (shown.sourceFamily, wanted.sourceFamily)
                return previous == next || retainsPreviousImage && previous.isReusable && next.isReusable
            }, held: { wanted, scale in wanted.heldPicture?.image(scale: scale) }, fetch: { wanted, scale throws(RenderingError) in try await wanted.picture().image(scale: scale) }, content: content)
    }
}

private struct ImageFetchKey<Request: Equatable & Sendable>: Equatable, Sendable {
    let request: Request
    let scale: CGFloat
}
