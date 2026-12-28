internal import CoreGraphics
internal import Encoding
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public protocol UnkeptEffect: Effect {}

public struct UnreadEffect: WarpStep {
    public let refusal: RenderingError.Refusal
    fileprivate let stated: JSONValue

    public func maps(in _: EffectFrame) -> [WarpMap] { [] }

    public func draw(in _: EffectFrame) -> EffectDraw { .unchanged }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [refusal] }
}

internal enum EffectLayer {
    case limit(EffectLimit)
    case number(AuthoredRecord.Member, String)
}

internal protocol WrappedEffect: Effect {
    associatedtype Base: Effect

    var base: Base { get }
    var layer: EffectLayer { get }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UnkeptEffect {
    public init(from _: any Decoder) throws(any Error) { throw RenderingError.refused(.init(.unfit, at: String(describing: Self.self), stating: "A \(String(describing: Self.self)) is made in code alone")) }

    public func encode(to _: any Encoder) throws(any Error) {
        throw RenderingError.refused(.init(.unfit, at: String(describing: Self.self), stating: "A \(String(describing: Self.self)) holds code or a texture of its own, so no design states it"))
    }
}

extension UnreadEffect: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self.init(refusal: .init(.unknown, stating: "This effect was kept as it was stated"), stated: try JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }

    internal init(_ stated: JSONValue, for error: RenderingError) { self.init(refusal: error.refusal ?? .init(.malformed, stating: "\(error)"), stated: stated) }
}

extension DesignParts {
    internal static func effects(_ info: [CodingUserInfoKey: Any]) -> DesignParts {
        let parts = of(info)
        parts.know(.effects)
        return parts
    }
}

// --- [WRAPPERS]

extension WrappedEffect {
    fileprivate static func read(from decoder: any Decoder) throws(any Error) -> Self {
        let stated = try JSONValue(from: decoder)
        switch stated.effect(by: DesignParts.effects(decoder.userInfo)) as? Self {
        case let effect?: return effect
        case nil: throw RenderingError.refused(.init(.unfit, at: stated["effect"]?.text, stating: "\(stated["effect"]?.text ?? "Nothing") is no \(String(describing: Self.self)) in this build"))
        }
    }

    fileprivate func write(to encoder: any Encoder) throws(any Error) {
        try statement(by: DesignParts.effects(encoder.userInfo)).encode(to: encoder)
    }
}

extension Limited: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try Self.read(from: decoder) }

    public func encode(to encoder: any Encoder) throws(any Error) { try write(to: encoder) }
}

extension DrivenEffect: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try Self.read(from: decoder) }

    public func encode(to encoder: any Encoder) throws(any Error) { try write(to: encoder) }
}

// --- [WRITING]

extension Effect {
    private var unwrapped: (base: any Effect, layers: [EffectLayer]) {
        func opened(_ wrapped: some WrappedEffect) -> (base: any Effect, layers: [EffectLayer]) {
            let inner = wrapped.base.unwrapped
            return (inner.base, inner.layers + [wrapped.layer])
        }
        return (self as? any WrappedEffect).map { wrapped in opened(wrapped) } ?? (self, [])
    }

    internal func statement(named name: String? = nil, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        let (base, layers) = unwrapped
        let own: JSONValue =
            switch base {
            case let unread as UnreadEffect: unread.stated
            case let kept: try parts.tagged(kept, by: "effect")
            }
        let stated = try layers.map { layer throws(RenderingError) -> (key: String, value: JSONValue) in
            switch layer {
            case .limit(let limit): return (key: "limits", value: try parts.encoded(limit))
            case .number(let member, let number): return (key: "following", value: (try member.stated(by: parts) ?? .object([:])).stating(["number": .string(number)]))
            }
        }
        let around: [String: JSONValue?] = Dictionary(grouping: stated) { row in row.key }.mapValues { rows -> JSONValue? in JSONValue.array(rows.map { row in row.value }) }
        return own.stating(around).stating(["name": name.map { name in .string(name) }])
    }
}

// --- [READING]

extension JSONValue {
    internal func effect(by parts: DesignParts) -> any Effect {
        switch Result(catching: { () throws(RenderingError) in try made(by: parts) }) {
        case .success(let effect): effect
        case .failure(let error): UnreadEffect(self, for: error)
        }
    }

    internal func effect<Kind>(by parts: DesignParts, else reason: String, _ unread: (UnreadEffect) -> Kind) -> Kind {
        let name = self["effect"]?.text
        return effect(by: parts) as? Kind ?? unread(UnreadEffect(self, for: .refused(.init(.unfit, at: name, stating: "\(name ?? "This") \(reason)"))))
    }

    private func made(by parts: DesignParts) throws(RenderingError) -> any Effect {
        func limited(_ effect: some Effect, by limit: EffectLimit) -> any Effect { Limited(base: effect, limit: limit) }
        let own = JSONValue.object((entries ?? [:]).filter { key, _ in !["name", "following", "limits"].contains(key) })
        let base: any Effect = try parts.untagged(own, by: "effect")
        let driven = try Self.wrapped(base, by: (self["following"]?.list ?? [])[...]) { effect, number throws(RenderingError) in try number.driving(effect, by: parts) }
        return try Self.wrapped(driven, by: (self["limits"]?.list ?? [])[...]) { effect, limit throws(RenderingError) in try limited(effect, by: parts.decoded(from: limit, at: "limits")) }
    }

    private static func wrapped(
        _ effect: any Effect, by layers: ArraySlice<Self>, _ wrap: (any Effect, Self) throws(RenderingError) -> any Effect
    ) throws(RenderingError) -> any Effect {
        switch layers.first {
        case nil: return effect
        case let layer?: return try wrapped(wrap(effect, layer), by: layers.dropFirst(), wrap)
        }
    }

    private func driving(_ effect: any Effect, by parts: DesignParts) throws(RenderingError) -> any Effect {
        let number = self["number"]?.text ?? ""
        let (record, place) = (String(number.prefix { letter in letter != "." }), String(number.drop { letter in letter != "." }.dropFirst()))
        let following = try Following(self, by: parts)
        let probe = EffectFrame(size: CGSize(width: 1_024, height: 1_024))
        func driven(_ effect: some DrawnEffect) -> (any Effect)? {
            let maps = (effect as? any WarpStep)?.maps(in: probe) ?? []
            let layouts = effect.draws(in: probe).compactMap { draw in draw.layout(of: record) } + maps.compactMap { map in map.layout(of: record) }
            return layouts.first.flatMap { layout in layout.member(at: place, following: following).map { member in DrivenEffect(base: effect, member: member, of: record, in: layout) } }
        }
        switch (effect as? any DrawnEffect).flatMap({ effect in driven(effect) }) {
        case let driven?: return driven
        case nil: throw .refused(.init(.unknown, at: number, stating: "\(String(describing: type(of: effect))) draws nothing with a number named \(number)"))
        }
    }
}
