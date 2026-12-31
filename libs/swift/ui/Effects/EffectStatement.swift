internal import Containers
internal import Encoding
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public protocol UnkeptEffect: Effect {}

public struct UnreadEffect: WarpStep {
    public let refusal: RenderingError.Refusal
    fileprivate let stated: JSONValue

    public func maps(in _: EffectFrame) -> [WarpMap] { [] }

    public func draw(in _: EffectFrame) -> EffectDraw { .unchanged }

    public func passes(in _: EffectFrame) -> [EffectPass] { [] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [refusal] }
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

enum EffectLayer {
    case limit(EffectLimit)
    case number(EffectNumber)

    var limit: EffectLimit? {
        switch self {
        case .limit(let limit): limit
        case .number: nil
        }
    }

    var number: EffectNumber? {
        switch self {
        case .number(let number): number
        case .limit: nil
        }
    }

    func wrapping(_ effect: any Effect) -> any Effect {
        func limited(_ effect: some Effect, by limit: EffectLimit) -> any Effect { Limited(base: effect, limit: limit) }
        func driven(_ effect: some DrawnEffect, by number: EffectNumber) -> any Effect { DrivenEffect(base: effect, number: number) }
        return switch (self, effect as? any DrawnEffect) {
        case (.limit(let limit), _): limited(effect, by: limit)
        case (.number(let number), let drawn?): driven(drawn, by: number)
        case (.number, nil): effect
        }
    }
}

protocol WrappedEffect: Effect {
    associatedtype Base: Effect

    var name: String? { get set }
    var base: Base { get }
    var layer: EffectLayer { get }
}

extension EffectNumber {
    init<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following, storage: RecordStorage<Record>?) {
        let layout = storage?.layout ?? RecordLayout(of: Record.self)
        let part = FieldMember.varying(member, following: following, storage: storage).part
        self.init(record: String(describing: Record.self), path: layout.path(of: part) ?? "", following: following, refusal: part.refusal)
    }

    fileprivate init(_ stated: JSONValue, by parts: DesignParts, at place: String) throws(RenderingError) {
        let named = stated["number"]?.words?.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false) ?? []
        try RenderingError.require(named.count == 2 && named.allSatisfy { part in !part.isEmpty }, .malformed, at: "\(place).number", stating: "A follower names its number as record.member")
        self.init(record: String(named[0]), path: String(named[1]), following: try Following(stated, by: parts, at: place))
    }

    fileprivate func stated(after limits: Int, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        try RenderingError.require(none: [refusal].compactMap(\.self))
        return .object(try following.stated(by: parts)).stating(["number": .string(name), "after": limits > 0 ? .integer(Int128(limits)) : nil])
    }
}

extension UnkeptEffect {
    public init(from _: any Decoder) throws(any Error) {
        throw RenderingError.refused(.init(.unfit, at: String(describing: Self.self), stating: "A \(String(describing: Self.self)) is made in code alone"))
    }

    public func encode(to _: any Encoder) throws(any Error) {
        throw RenderingError.refused(.init(.unfit, at: String(describing: Self.self), stating: "A \(String(describing: Self.self)) holds code or a texture of its own, so no design states it"))
    }
}

extension UnreadEffect: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self.init(refusal: .init(.unknown, stating: "This effect was kept as it was stated"), stated: try JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }

    fileprivate init(_ stated: JSONValue, for error: RenderingError) { self.init(refusal: error.refusal ?? .init(.malformed, stating: "\(error)"), stated: stated) }
}

extension WrappedEffect {
    fileprivate static func read(from decoder: any Decoder) throws(any Error) -> Self {
        let stated = try JSONValue(from: decoder)
        switch try stated.effect(by: DesignParts.effects(decoder.userInfo)) as? Self {
        case let effect?: return effect.with { effect in effect.name = stated["name"]?.words }
        case nil: throw RenderingError.refused(.init(.unfit, at: stated["effect"]?.text, stating: "\(stated["effect"]?.text ?? "Nothing") is no \(String(describing: Self.self)) in this build"))
        }
    }

    fileprivate func write(to encoder: any Encoder) throws(any Error) { try statement(by: DesignParts.effects(encoder.userInfo)).encode(to: encoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesignParts {
    static func effects(_ info: [CodingUserInfoKey: Any]) -> DesignParts {
        let parts = of(info)
        parts.know(.effects)
        return parts
    }
}

// --- [WRAPPERS]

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
    func statement(named name: String? = nil, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        let nest = Array(sequence(first: self as any Effect) { effect in (effect as? any WrappedEffect)?.base })
        let layers = Array(nest.compactMap { effect in (effect as? any WrappedEffect)?.layer }.reversed())
        let limits = try layers.compactMap(\.limit).map { limit throws(RenderingError) in try parts.encoded(limit) }
        let places = layers.indices.filter { place in layers[place].number != nil }
        let following = try zip(places.indices, zip(places, layers.compactMap(\.number))).map { index, entry throws(RenderingError) in try entry.1.stated(after: entry.0 - index, by: parts) }
        return switch nest[nest.count - 1] {
        case let unread as UnreadEffect: unread.stated
        case let base:
            try parts.tagged(base, by: "effect").stating([
                "limits": limits.isEmpty ? nil : .array(limits), "following": following.isEmpty ? nil : .array(following),
                "name": (name ?? (self as? any WrappedEffect)?.name).map(JSONValue.string)
            ])
        }
    }
}

// --- [READING]

extension JSONValue {
    fileprivate var words: String? {
        switch self {
        case .string(let words): words
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: nil
        }
    }

    func entry<Kind>(by parts: DesignParts, else reason: String, keeping unread: (UnreadEffect) -> Kind) -> (name: String?, effect: Kind) {
        let kind = self["effect"]?.text
        let effect: Kind =
            switch Result(catching: { () throws(RenderingError) in try effect(by: parts) }) {
            case .success(let effect): effect as? Kind ?? unread(UnreadEffect(self, for: .refused(.init(.unfit, at: kind, stating: "\(kind ?? "This") \(reason)"))))
            case .failure(let error): unread(UnreadEffect(self, for: error))
            }
        return (self["name"]?.words, effect)
    }

    fileprivate func effect(by parts: DesignParts) throws(RenderingError) -> any Effect {
        let wrapping: Set = ["name", "following", "limits"]
        try RenderingError.require(self["name"].map { name in name.words != nil } ?? true, .malformed, at: "name", stating: "An effect is named by text")
        let base: any Effect = try parts.untagged(.object((entries ?? [:]).filter { key, _ in !wrapping.contains(key) }), by: "effect")
        let limits = try layers("limits").enumerated().map { index, limit throws(RenderingError) in EffectLayer.limit(try parts.decoded(from: limit, at: "limits[\(index)]")) }
        let numbers = try layers("following").enumerated().map { index, follower throws(RenderingError) in
            (after: try follower.count("after", at: "following[\(index)]"), layer: EffectLayer.number(try EffectNumber(follower, by: parts, at: "following[\(index)]")))
        }
        let starts = [0] + numbers.map(\.after)
        let misplaced = numbers.indices.first { index in numbers[index].after < starts[index] || numbers[index].after > limits.count }
        try RenderingError.require(numbers.isEmpty || base is any DrawnEffect, .unfit, at: "following", stating: "\(String(describing: type(of: base))) draws no record a number can follow")
        try RenderingError.require(misplaced == nil, .unfit, at: "following[\(misplaced ?? 0)].after", stating: "Followers count the limits they enclose in order, and this effect has \(limits.count)")
        let driven = zip(starts, numbers).flatMap { start, number in limits[start..<number.after] + [number.layer] }
        return (driven + limits[(numbers.last?.after ?? 0)...]).reduce(base) { effect, layer in layer.wrapping(effect) }
    }

    private func layers(_ key: String) throws(RenderingError) -> [Self] {
        try self[key].map { stated throws(RenderingError) in
            try RenderingError.require(stated.list, or: .refused(.init(.malformed, at: key, stating: "\(key) is a list")))
        } ?? []
    }

    private func count(_ key: String, at place: String) throws(RenderingError) -> Int {
        let whole: Int? =
            switch self[key] {
            case nil: 0
            case .integer(let count)?: Int(exactly: count)
            case .unsignedInteger(let count)?: Int(exactly: count)
            case .number(let count)?: Int(exactly: count)
            case .null?, .bool?, .string?, .array?, .object?: nil
            }
        return try RenderingError.require(whole, or: .refused(.init(.malformed, at: "\(place).\(key)", stating: "\(key) is a whole number")))
    }
}
