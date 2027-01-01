public import CoreGraphics
internal import Encoding
internal import Foundation
internal import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ImageFetchKey<Request: Equatable & Sendable>: Equatable, Sendable {
    let request: Request
    let scale: CGFloat
}

public struct FetchedImage<Request: Equatable & Sendable, Failure: Error, Content: View>: View {
    @Environment(\.displayScale) private var displayScale

    private let scale: CGFloat?
    private let render: (CGFloat) -> ImageFetch<ImageFetchKey<Request>, Image, Failure, Content>

    public init(
        request: Request?, scale: CGFloat? = nil, reloadsOnAppear: Bool = true, retains: @escaping (_ shown: Request, _ wanted: Request) -> Bool = { _, _ in false },
        held: @escaping (Request, CGFloat) -> Image? = { _, _ in nil }, fetch: @escaping @Sendable (Request, CGFloat) async throws(Failure) -> Image,
        @ContentBuilder content: @escaping (Result<Image, Failure>?) -> Content
    ) {
        self.scale = scale
        render = { scale in
            ImageFetch(
                request: request.map { ImageFetchKey(request: $0, scale: scale) }, reloadsOnAppear: reloadsOnAppear, retains: { shown, wanted in retains(shown.request, wanted.request) },
                held: { held($0.request, $0.scale) }, fetch: { key throws(Failure) in try await fetch(key.request, key.scale) }, onFailure: nil, content: { phase, _ in content(phase) })
        }
    }

    public var body: some View { render(scale.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (displayScale.isFinite && displayScale > 0 ? displayScale : 1)) }
}

extension FetchedImage where Request == ThumbnailRequest, Failure == RenderingError {
    public init(_ request: ThumbnailRequest?, scale: CGFloat? = nil, retainsPreviousImage: Bool = false, @ContentBuilder content: @escaping (Result<Image, RenderingError>?) -> Content) {
        self.init(
            request: request, scale: scale, reloadsOnAppear: request?.sourceFamily.isImmutable == false,
            retains: { shown, wanted in
                let (previous, next) = (shown.sourceFamily, wanted.sourceFamily)
                return previous == next || retainsPreviousImage && previous.isReusable && next.isReusable
            }, held: { wanted, scale in wanted.heldPicture?.image(scale: scale) }, fetch: { wanted, scale throws(RenderingError) in try await wanted.picture().image(scale: scale) }, content: content)
    }
}

struct ImageFetch<Key: Equatable & Sendable, Value: Sendable, Failure: Error, Content: View>: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme.motion) private var motion
    @State private var answer = ImageLoad<Key, Value, Failure>.idle

    let request: Key?
    let reloadsOnAppear: Bool
    let retains: (Key, Key) -> Bool
    let held: (Key) -> Value?
    let fetch: @Sendable (Key) async throws(Failure) -> Value
    let onFailure: (@MainActor (Key, Failure) -> Void)?
    let content: (Result<Value, Failure>?, Value?) -> Content

    var body: some View {
        let result = request.flatMap(answer.result)
        let previous = request.flatMap { key in answer.shown.flatMap { retains($0.key, key) ? $0 : nil } }
        let reused = !reloadsOnAppear && previous?.key == request ? previous?.value : nil
        let cached = result == nil ? reused ?? request.flatMap(held) : nil
        let shown = result?.success ?? cached ?? previous?.value
        content(result ?? shown.map(Result.success), shown).task(id: request) {
            switch (request, cached) {
            case _ where Task.isCancelled: ()
            case (nil, _): answer = .idle
            case (.some, _) where !reloadsOnAppear && result?.success != nil: ()
            case (let key?, let cached?): answer = .finished(key, .success(cached))
            case (let key?, nil):
                let invocation = answer.begin(key, retaining: previous)
                let outcome = await Result(catching: { () async throws(Failure) in try await fetch(key) })
                let fade = previous != nil && outcome.success != nil ? motion.animation(.micro, policy: max(motionPolicy, .reduced)) : nil
                let delivered = withAnimation(fade) { answer.finish(outcome, for: invocation, retainingOnFailure: true) }
                switch delivered {
                case .failure(let error)?: onFailure?(key, error)
                case .success?, nil: ()
                }
            }
        }
    }
}

enum ImageLoad<Key: Equatable, Value, Failure: Error> {
    case idle
    case pending(Key, invocation: UUID, previous: (key: Key, value: Value)?)
    case finished(Key, Result<Value, Failure>, previous: (key: Key, value: Value)? = nil)

    var shown: (key: Key, value: Value)? {
        switch self {
        case .pending(_, _, let previous), .finished(_, .failure, let previous): previous
        case .finished(let key, .success(let value), _): (key, value)
        case .idle: nil
        }
    }

    func result(for key: Key) -> Result<Value, Failure>? {
        switch self {
        case .finished(key, let outcome, _): outcome
        case .idle, .pending, .finished: nil
        }
    }

    mutating func begin(_ key: Key, retaining previous: (key: Key, value: Value)? = nil) -> UUID {
        let invocation = UUID()
        self = .pending(key, invocation: invocation, previous: previous)
        return invocation
    }

    mutating func finish(_ outcome: Result<Value, Failure>, for invocation: UUID, cancelled: Bool = Task.isCancelled, retainingOnFailure: Bool = false) -> Result<Value, Failure>? {
        switch self {
        case .pending(let key, invocation, let previous):
            let retained = retainingOnFailure && outcome.failure != nil ? previous : nil
            self = cancelled ? previous.map { .finished($0.key, .success($0.value)) } ?? .idle : .finished(key, outcome, previous: retained)
            return cancelled ? nil : outcome
        case .idle, .pending, .finished: return nil
        }
    }
}
