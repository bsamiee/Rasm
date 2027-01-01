internal import Algorithms
internal import Containers
internal import Encoding
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public protocol UnkeptEffect: Effect {}

extension UnkeptEffect {
    public init(from _: any Decoder) throws(any Error) {
        throw RenderingError.refused(.init(.unfit, at: String(describing: Self.self), stating: "A \(String(describing: Self.self)) is made in code alone"))
    }

    public func encode(to _: any Encoder) throws(any Error) {
        throw RenderingError.refused(.init(.unfit, at: String(describing: Self.self), stating: "A \(String(describing: Self.self)) holds code or a texture of its own, so no design states it"))
    }
}

protocol WrappedEffect: Effect {
    associatedtype Base: Effect

    var name: String? { get set }
    var base: Base { get }
    var layer: EffectLayer { get }
}

extension WrappedEffect {
    var isShown: Bool { layer.limit?.mix.value != 0 && ((base as? any WrappedEffect)?.isShown ?? true) }

    fileprivate static func read(from decoder: any Decoder) throws(any Error) -> Self {
        let stated = try JSONValue(from: decoder)
        let value = try stated.effect(by: DesignParts.effects(decoder.userInfo)) as? Self
        let effect = try RenderingError.require(value, or: .refused(.init(.unfit, at: stated["effect"]?.text, stating: "\(stated["effect"]?.text ?? "Nothing") is no \(Self.self) in this build")))
        return effect.with { $0.name = stated["name"]?.literal }
    }

    fileprivate func write(to encoder: any Encoder) throws(any Error) { try statement(by: DesignParts.effects(encoder.userInfo)).encode(to: encoder) }
}

public struct UnreadEffect: WarpStep {
    public let refusal: RenderingError.Refusal
    fileprivate let stated: JSONValue

    public func maps(in _: EffectFrame) -> [WarpMap] { [] }
    public func draw(in _: EffectFrame) -> EffectDraw { .unchanged }
    public func passes(in _: EffectFrame) -> [EffectPass] { [] }
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [refusal] }
}

extension UnreadEffect: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self.init(refusal: .init(.unknown, stating: "This effect was kept as it was stated"), stated: try JSONValue(from: decoder)) }
    fileprivate init(_ stated: JSONValue, for error: RenderingError) { self.init(refusal: error.refusal ?? .init(.malformed, stating: "\(error)"), stated: stated) }

    public func encode(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }
}

struct EffectNumber: Equatable, Sendable {
    let record: String
    let path: String
    let following: Following
    var refusal: RenderingError.Refusal? = nil

    var name: String { "\(record).\(path)" }
    var absent: RenderingError { .refused(refusal ?? .init(.unknown, at: "number", stating: "This effect draws nothing with one number named \(name)")) }

    func member(of layout: RecordLayout) -> AuthoredRecord.Member? { refusal == nil ? layout.member(at: path, following: following) : nil }
}

extension EffectNumber {
    init<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following, storage: RecordStorage<Record>?) {
        let layout = storage?.layout ?? RecordLayout(of: Record.self)
        let part = FieldMember.varying(member, following: following, storage: storage).part
        self.init(record: String(describing: Record.self), path: layout.path(of: part) ?? "", following: following, refusal: part.refusal)
    }

    fileprivate init(_ stated: JSONValue, by parts: DesignParts, at place: String) throws(RenderingError) {
        let named = stated["number"]?.literal?.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false) ?? []
        try RenderingError.require(named.count == 2 && named.allSatisfy { part in !part.isEmpty }, .malformed, at: "\(place).number", stating: "A follower names its number as record.member")
        self.init(record: String(named[0]), path: String(named[1]), following: try Following(stated, by: parts, at: place))
    }

    fileprivate func stated(after limits: Int, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        try RenderingError.require(!path.isEmpty && refusal == nil, absent)
        return .object(try following.stated(by: parts)).stating(["number": .string(name), "after": limits > 0 ? .integer(Int128(limits)) : nil])
    }
}

enum EffectLayer: Sendable {
    case limit(EffectLimit)
    case number(EffectNumber)

    var limit: EffectLimit? {
        switch self {
        case .limit(let limit): limit
        case .number: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesignParts {
    static func effects(_ info: [CodingUserInfoKey: Any]) -> DesignParts {
        let parts = of(info)
        parts.know(.effects)
        return parts
    }
}

// --- [WRAPPERS] ------------------------------------------------------------------------

extension Limited: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try Self.read(from: decoder) }

    public func encode(to encoder: any Encoder) throws(any Error) { try write(to: encoder) }
}

extension DrivenEffect: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try Self.read(from: decoder) }

    public func encode(to encoder: any Encoder) throws(any Error) { try write(to: encoder) }
}

// --- [WRITING] -------------------------------------------------------------------------

extension Effect {
    var nesting: UnfoldFirstSequence<any Effect> { sequence(first: self as any Effect) { effect in (effect as? any WrappedEffect)?.base } }

    var composition: (base: any Effect, name: String?, limits: [EffectLimit], following: [(offset: Int, number: EffectNumber)]) {
        let wrappers = nesting.compactMap { effect in effect as? any WrappedEffect }
        let layers = wrappers.reversed()
        let following = layers.enumerated().compactMap { offset, wrapper -> (Int, EffectNumber)? in
            switch wrapper.layer {
            case .limit: nil
            case .number(let number): (offset, number)
            }
        }
        return (wrappers.last?.base ?? self, wrappers.firstNonNil(\.name), layers.compactMap(\.layer.limit), following)
    }

    func statement(named name: String? = nil, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        let (base, authored, limits, followers) = composition
        switch base {
        case let unread as UnreadEffect: return unread.stated
        case let base:
            let limits = try limits.map { limit throws(RenderingError) in try parts.encoded(limit) }
            let following = try followers.enumerated().map { index, follower throws(RenderingError) in try follower.number.stated(after: follower.offset - index, by: parts) }
            return try parts.tagged(base, by: "effect").stating([
                "limits": limits.isEmpty ? nil : .array(limits), "following": following.isEmpty ? nil : .array(following), "name": (name ?? authored).map(JSONValue.string)
            ])
        }
    }
}

// --- [READING] -------------------------------------------------------------------------

extension JSONValue {
    var literal: String? {
        switch self {
        case .string(let text): text
        default: nil
        }
    }

    func entry<Kind>(by parts: DesignParts, else reason: String, keeping unread: (UnreadEffect) -> Kind) -> (name: String?, effect: Kind) {
        let name = self["name"]?.literal
        do throws(RenderingError) {
            let kind = self["effect"]?.text
            let value = try effect(by: parts) as? Kind
            return (name, try RenderingError.require(value, or: .refused(.init(.unfit, at: kind, stating: "\(kind ?? "This") \(reason)"))))
        } catch { return (name, unread(UnreadEffect(self, for: error))) }
    }

    fileprivate func effect(by parts: DesignParts) throws(RenderingError) -> any Effect {
        try RenderingError.require(self["name"] == nil || self["name"]?.literal != nil, .malformed, at: "name", stating: "An effect is named by text")
        let fields = (entries ?? [:]).filter { key, _ in key != "name" && key != "following" && key != "limits" }
        let base: any Effect = try parts.untagged(.object(fields), by: "effect")
        let limits = try layers("limits").enumerated().map { index, limit throws(RenderingError) in try parts.decoded(EffectLimit.self, from: limit, at: "limits[\(index)]") }
        func limited(_ effect: any Effect, within layers: ArraySlice<EffectLimit>) -> any Effect { layers.reduce(effect) { effect, limit in effect.limited(by: limit, named: nil) } }
        let result = try layers("following").enumerated().folded(from: (effect: base, after: 0)) { state, entry throws(RenderingError) in
            let place = "following[\(entry.offset)]"
            let count = entry.element["after"] ?? .integer(0)
            let after = try RenderingError.require(count.whole(as: Int.self), or: .refused(.init(.malformed, at: "\(place).after", stating: "after is a whole number")))
            try RenderingError.require(
                (state.after...limits.count).contains(after), .unfit, at: "\(place).after", stating: "Followers count the limits they enclose in order, and this effect has \(limits.count)")
            let number = try EffectNumber(entry.element, by: parts, at: place)
            let inner = limited(state.effect, within: limits[state.after..<after])
            let drawn = try RenderingError.require(
                inner as? any DrawnEffect, or: .refused(.init(.unfit, at: "following", stating: "\(String(describing: type(of: base))) draws no record a number can follow")))
            return (drawn.driven(by: number), after)
        }
        return limited(result.effect, within: limits[result.after...])
    }

    private func layers(_ key: String) throws(RenderingError) -> [Self] {
        try RenderingError.require((self[key] ?? .array([])).list, or: .refused(.init(.malformed, at: key, stating: "\(key) is a list")))
    }
}

extension DrawnEffect { fileprivate func driven(by number: EffectNumber) -> any Effect { DrivenEffect(base: self, number: number) } }
