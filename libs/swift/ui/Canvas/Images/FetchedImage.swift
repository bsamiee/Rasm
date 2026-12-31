public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct FetchedImage<Request: Equatable & Sendable, Failure: Error, Content: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme.motion) private var motion

    @State private var answer = ImageLoad<ImageFetchKey<Request>, Image, Failure>.idle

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
        let pixelsPerPoint = scale.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (displayScale.isFinite && displayScale > 0 ? displayScale : 1)
        let key = request.map { wanted in ImageFetchKey(request: wanted, scale: pixelsPerPoint) }
        let exact = key.flatMap { answer.result(for: $0) }
        let cached = exact == nil ? key.flatMap { held($0.request, $0.scale) } : nil
        let shown = exact ?? (cached ?? request.flatMap { retained(for: $0)?.value }).map(Result.success)
        content(shown).task(id: key) { await load(key, cached: cached) }
    }

    private func retained(for request: Request) -> (key: ImageFetchKey<Request>, value: Image)? { answer.shown.flatMap { shown in retains(shown.key.request, request) ? shown : nil } }

    private func load(_ key: ImageFetchKey<Request>?, cached: Image?) async {
        switch (key, cached) {
        case _ where Task.isCancelled: ()
        case (nil, _): answer = .idle
        case (let key?, let cached?): answer = .finished(key, .success(cached))
        case (let key?, nil):
            let previous = retained(for: key.request)
            let invocation = answer.begin(key, retaining: previous)
            let outcome = await Result(catching: { () async throws(Failure) in try await fetch(key.request, key.scale) })
            let fade = previous != nil && outcome.success != nil ? motion.animation(.micro, policy: max(motionPolicy, .reduced)) : nil
            withAnimation(fade) { _ = answer.finish(outcome, for: invocation) }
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

enum ImageLoad<Key: Equatable, Value, Failure: Error> {
    struct Invocation: Equatable {
        let key: Key
        let id = UUID()
    }

    case idle
    case pending(Invocation, previous: (key: Key, value: Value)?)
    case finished(Key, Result<Value, Failure>)

    var shown: (key: Key, value: Value)? {
        switch self {
        case .pending(_, let previous): previous
        case .finished(let key, .success(let value)): (key, value)
        case .idle, .finished(_, .failure): nil
        }
    }

    func result(for key: Key) -> Result<Value, Failure>? {
        switch self {
        case .finished(key, let outcome): outcome
        case .idle, .pending, .finished: nil
        }
    }

    mutating func begin(_ key: Key, retaining previous: (key: Key, value: Value)? = nil) -> Invocation {
        let work = Invocation(key: key)
        self = .pending(work, previous: previous)
        return work
    }

    mutating func finish(_ outcome: Result<Value, Failure>, for work: Invocation, cancelled: Bool = Task.isCancelled) -> Result<Value, Failure>? {
        switch self {
        case .pending(work, let previous) where cancelled:
            self = previous.map { key, value in .finished(key, .success(value)) } ?? .idle
            return nil
        case .pending(work, _):
            self = .finished(work.key, outcome)
            return outcome
        case .idle, .pending, .finished: return nil
        }
    }
}
