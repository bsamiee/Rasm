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
    case control(FieldControl, of: String, place: String)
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

// --- [WRAPPERS]

extension WrappedEffect {
    fileprivate static func read(from decoder: any Decoder) throws(any Error) -> Self {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.of(decoder.userInfo))
        parts.know(.effects)
        switch stated.effect(by: parts) as? Self {
        case let effect?: return effect
        case nil: throw RenderingError.refused(.init(.unfit, at: stated["effect"]?.text, stating: "\(stated["effect"]?.text ?? "Nothing") is no \(String(describing: Self.self)) in this build"))
        }
    }

    fileprivate func write(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        parts.know(.effects)
        try statement(by: parts).encode(to: encoder)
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

extension Warp.Driven: Codable {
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
        let own: [String: JSONValue] =
            switch base {
            case let unread as UnreadEffect: unread.stated.entries ?? [:]
            case let kept as any Effect & Encodable: try parts.tagged(kept, by: "effect")
            default: throw .refused(.init(.unfit, at: String(describing: type(of: base)), stating: "\(String(describing: type(of: base))) has no written form until it is Codable"))
            }
        let controls = try layers.map { layer throws(RenderingError) in try layer.control(by: parts) }.compactMap(\.self)
        let limits = try layers.map { layer throws(RenderingError) in try layer.limit(by: parts) }.compactMap(\.self)
        let around: [String: JSONValue?] = [
            "name": name.map { name in .string(name) }, "following": controls.isEmpty ? nil : .array(controls), "limits": limits.isEmpty ? nil : .array(limits)
        ]
        return .object(own.merging(around.compactMapValues(\.self)) { _, around in around })
    }
}

extension EffectLayer {
    fileprivate func control(by parts: DesignParts) throws(RenderingError) -> JSONValue? {
        switch self {
        case .limit: return nil
        case .control(let control, let record, let place):
            return .object(try control.following.stated(by: parts, lanes: control.lanes).merging(["number": .string("\(record).\(place)")]) { _, number in number })
        }
    }

    fileprivate func limit(by parts: DesignParts) throws(RenderingError) -> JSONValue? {
        switch self {
        case .limit(let limit): return try parts.encoded(limit)
        case .control: return nil
        }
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

    private func made(by parts: DesignParts) throws(RenderingError) -> any Effect {
        let entries = entries ?? [:]
        let name = entries["effect"]?.text ?? "Nothing"
        let own = entries.filter { key, _ in !["name", "following", "limits"].contains(key) }
        func decoded<Kept: Effect & Decodable>(_: Kept.Type) throws(RenderingError) -> any Effect { try parts.decoded(Kept.self, from: DesignParts.untagged(own, by: "effect"), at: entries["name"]?.text ?? name) }
        let base: any Effect =
            switch parts.kind(of: entries, by: "effect") {
            case let kept as any (Effect & Decodable).Type: try decoded(kept)
            case .some, nil: throw .refused(.init(.unknown, at: name, stating: "This build has no effect named \(name). It stays in the design and draws nothing"))
            }
        let driven = try Self.driven(base, by: (entries["following"]?.list ?? [])[...], parts)
        return try Self.limited(driven, by: (entries["limits"]?.list ?? [])[...], parts)
    }

    private static func driven(_ effect: any Effect, by controls: ArraySlice<Self>, _ parts: DesignParts) throws(RenderingError) -> any Effect {
        switch controls.first {
        case nil: return effect
        case let control?: return try driven(control.driving(effect, by: parts), by: controls.dropFirst(), parts)
        }
    }

    private func driving(_ effect: any Effect, by parts: DesignParts) throws(RenderingError) -> any Effect {
        let number = self["number"]?.text ?? ""
        let (record, place) = (String(number.prefix { letter in letter != "." }), String(number.drop { letter in letter != "." }.dropFirst()))
        let following = try Following(entries ?? [:], by: parts)
        let probe = EffectFrame(size: CGSize(width: 1_024, height: 1_024))
        func warped(_ step: some WarpStep) -> (any Effect)? {
            step.maps(in: probe).compactMap { map in map.layout(of: record) }.first.flatMap { layout in
                layout.control(at: place, following: following).map { control in Warp.Driven(base: step, control: control, of: record, in: layout) }
            }
        }
        func drawn(_ effect: some DrawnEffect) -> (any Effect)? {
            effect.draws(in: probe).compactMap { draw in draw.layout(of: record) }.first.flatMap { layout in
                layout.control(at: place, following: following).map { control in DrivenEffect(base: effect, control: control, of: record, in: layout) }
            }
        }
        let driven = (effect as? any WarpStep).flatMap { step in warped(step) } ?? (effect as? any DrawnEffect).flatMap { effect in drawn(effect) }
        switch driven {
        case let driven?: return driven
        case nil: throw .refused(.init(.unknown, at: number, stating: "\(String(describing: type(of: effect))) draws nothing with a number named \(number)"))
        }
    }

    private static func limited(_ effect: any Effect, by limits: ArraySlice<Self>, _ parts: DesignParts) throws(RenderingError) -> any Effect {
        func limited(_ effect: some Effect, by limit: EffectLimit) -> any Effect { Limited(base: effect, limit: limit) }
        switch limits.first {
        case nil: return effect
        case let limit?: return try Self.limited(limited(effect, by: parts.decoded(EffectLimit.self, from: limit, at: "limits")), by: limits.dropFirst(), parts)
        }
    }
}
