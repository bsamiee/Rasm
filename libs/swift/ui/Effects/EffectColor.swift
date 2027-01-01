public import Color
internal import Encoding
public import ParametersLayout
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public indirect enum EffectColor: Hashable, Sendable {
    case stated(Color)
    case light(SIMD4<Float>, headroom: Float? = nil)
    case theme(SolvedColorScheme.Role)
    case mixed(Self, Self, share: Float)
    case faded(Self, to: Float)

    public static let white = Self.stated(.white)
    public static let black = Self.stated(.black)
    public static let clear = Self.stated(.clear)

    public init(_ color: PerceptualColor) { self = .light(color.linearRGBA(.sRGB), headroom: color.headroom.map(Float.init)) }

    public static func light(_ light: packed_float3, opacity: Float = 1) -> Self { .light(SIMD4(light.x, light.y, light.z, opacity)) }

    public func opacity(_ opacity: Double) -> Self { .faded(self, to: Float(opacity)) }

    public func displayP3(in context: EffectContext) -> SIMD4<Float> { resolved(in: context).displayP3 }
    public func sRGB(in context: EffectContext) -> SIMD4<Float> { resolved(in: context).sRGB }

    func resolved(in context: EffectContext) -> EffectContext.ResolvedColor {
        enum Step {
            case color(EffectColor)
            case second(EffectColor, Float)
            case mix(EffectContext.ResolvedColor, Float)
            case fade(Float)
        }

        var value = EffectContext.ResolvedColor.clear
        var pending = [Step.color(self)]
        while let step = pending.popLast() {
            switch step {
            case .color(.stated(let color)): value = context.resolved(color)
            case .color(.light(let light, let headroom)): value = .init(sRGB: light, headroom: headroom)
            case .color(.theme(let role)): value = context.resolved(role)
            case .color(.mixed(let first, _, let share)) where share.unitClamped == 0: pending.append(.color(first))
            case .color(.mixed(_, let second, let share)) where share.unitClamped == 1: pending.append(.color(second))
            case .color(.mixed(let first, let second, let share)):
                pending.append(.second(second, share))
                pending.append(.color(first))
            case .color(.faded(let color, let opacity)):
                pending.append(.fade(opacity))
                pending.append(.color(color))
            case .second(let color, let share):
                pending.append(.mix(value, share))
                pending.append(.color(color))
            case .mix(let first, let share): value = first.mixed(with: value, share: share)
            case .fade(let opacity): value = value.faded(by: opacity)
            }
        }
        return value
    }
}

extension EffectColor: Codable {
    private enum CodingKeys: String, CodingKey { case theme, color, opacity, mixed, share, light, headroom }

    private static let palette: (colors: [String: Color], names: [Color: String]) = {
        let entries: KeyValuePairs<String, Color> = [
            "red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint, "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple, "pink": .pink,
            "brown": .brown, "white": .white, "gray": .gray, "black": .black, "clear": .clear, "primary": .primary, "secondary": .secondary
        ]
        return (Dictionary(uniqueKeysWithValues: entries.lazy.map { ($0.key, $0.value) }), Dictionary(entries.lazy.map { ($0.value, $0.key) }) { first, _ in first })
    }()

    public init(from decoder: any Decoder) throws(any Error) { self = try Self(JSONValue(from: decoder), at: decoder.codingPath) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        func number(_ value: Float, for key: CodingKeys) throws(EncodingError) -> Float {
            try EncodingError.require(
                value.isFinite && (key != .headroom || value >= 1),
                .invalidValue(value, .init(codingPath: encoder.codingPath + [key], debugDescription: key == .headroom ? "Color headroom must be finite and at least 1" : "Expected a finite number")))
            return value
        }

        switch self {
        case .stated(let color):
            switch Self.palette.names[color] {
            case let name?: try name.encode(to: encoder)
            case nil:
                let value = try EncodingError.require(
                    EffectContext.captured(color), or: .invalidValue(color, .init(codingPath: encoder.codingPath, debugDescription: "Capture this color in its drawing environment before saving")))
                try Self.light(value.sRGB, headroom: value.headroom).encode(to: encoder)
            }
        case .theme(let role):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(role, forKey: .theme)
        case .light(let rgba, let headroom):
            switch (rgba.indices.first { index in !rgba[index].isFinite }, headroom) {
            case (let index?, _):
                let path = headroom == nil ? encoder.codingPath : encoder.codingPath + [CodingKeys.light]
                throw EncodingError.invalidValue(rgba[index], .init(codingPath: path + [index.codingKey], debugDescription: "Expected a finite number"))
            case (nil, nil): try rgba.encode(to: encoder)
            case (nil, let peak?):
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(rgba, forKey: .light)
                try fields.encode(number(peak, for: .headroom), forKey: .headroom)
            }
        case .mixed(let first, let second, let share):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode([first, second], forKey: .mixed)
            try fields.encode(number(share, for: .share), forKey: .share)
        case .faded(let color, let opacity):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(color, forKey: .color)
            try fields.encode(number(opacity, for: .opacity), forKey: .opacity)
        }
    }

    private init(_ value: JSONValue, at path: [any CodingKey]) throws(any Error) {
        func malformed(_ message: String, at location: [any CodingKey]) -> DecodingError { .dataCorrupted(.init(codingPath: location, debugDescription: message)) }

        func number(_ value: JSONValue, at location: [any CodingKey]) throws(DecodingError) -> Float {
            let scalar: Float? =
                switch value {
                case .number(let real): Float(real)
                default: Float(exactly: value)
                }
            return switch scalar {
            case let scalar? where scalar.isFinite: scalar
            default: throw malformed("Expected a finite number representable as a Float", at: location)
            }
        }

        func light(_ stated: JSONValue, at location: [any CodingKey]) throws(DecodingError) -> SIMD4<Float> {
            switch stated {
            case .array(let lanes) where (3...4).contains(lanes.count):
                func lane(_ index: Int) throws(DecodingError) -> Float { try number(lanes[index], at: location + [index.codingKey]) }
                return try SIMD4(lane(0), lane(1), lane(2), lanes.count == 4 ? lane(3) : 1)
            default: throw malformed("Expected linear red, green, blue and optional opacity", at: location)
            }
        }

        func field(_ key: CodingKeys) throws(DecodingError) -> Float? {
            let extra = [CodingKeys.headroom, .opacity, .share].first { $0 != key && value[$0.rawValue] != nil }
            return switch extra {
            case let extra?: throw malformed("This modifier belongs to a different color expression", at: path + [extra])
            case nil:
                try value[key.rawValue].map { value throws(DecodingError) in
                    try DecodingError.require(key != .headroom || Double(exactly: value).map { $0 >= 1 } == true, malformed("Color headroom must be at least 1", at: path + [key]))
                    return try number(value, at: path + [key])
                }
            }
        }

        switch value {
        case .string(let name): self = try .stated(RenderingError.require(Self.palette.colors[name], or: .refused(.init(.unknown, at: DesignParts.path(for: path), stating: "Unknown color \(name)"))))
        case .array: self = try .light(light(value, at: path))
        case .object(let fields):
            func property(_ key: CodingKeys) -> JSONValue? { fields[key.rawValue] }
            switch (property(.theme), property(.mixed), property(.color), property(.light)) {
            case (let theme?, _, _, _):
                let role = fields.count == 1 ? theme.literal.flatMap(SolvedColorScheme.Role.init(rawValue:)) : nil
                self = try .theme(RenderingError.require(role, or: .refused(.init(.unknown, at: DesignParts.path(for: path + [CodingKeys.theme]), stating: "A theme color requires one role"))))
            case (nil, .array(let pair)?, nil, nil) where pair.count == 2:
                let operands = path + [CodingKeys.mixed]
                self = try .mixed(Self(pair[0], at: operands + [0.codingKey]), Self(pair[1], at: operands + [1.codingKey]), share: field(.share) ?? 0.5)
            case (nil, .some, nil, nil): throw malformed("A mix requires two colors", at: path + [CodingKeys.mixed])
            case (nil, nil, let color?, nil): self = try .faded(Self(color, at: path + [CodingKeys.color]), to: field(.opacity) ?? 1)
            case (nil, nil, nil, let stated?): self = try .light(light(stated, at: path + [CodingKeys.light]), headroom: field(.headroom))
            default: throw malformed("Expected one theme, mix, fade or light", at: path)
            }
        default: throw malformed("Expected a name, linear light, theme, mix or fade", at: path)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint { var unitClamped: Self { isNaN ? 0 : Swift.min(Swift.max(self, 0), 1) } }

extension SIMD4<Float> {
    func faded(by share: Float) -> Self { Self(x, y, z, w * share.unitClamped) }
    func shone(by gain: Float) -> packed_float3 { packed_float3(gain * w * SIMD3(x, y, z)) }
}
