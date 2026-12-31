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

    private static let named: KeyValuePairs<String, Color> = [
        "red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint, "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple, "pink": .pink,
        "brown": .brown, "white": .white, "gray": .gray, "black": .black, "clear": .clear, "primary": .primary, "secondary": .secondary
    ]

    public init(from decoder: any Decoder) throws(any Error) { self = try Self(JSONValue(from: decoder), at: decoder.codingPath) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        func number(_ value: Float, for key: CodingKeys) throws(EncodingError) -> Float {
            if value.isFinite, key != .headroom || value >= 1 {
                value
            } else {
                throw .invalidValue(
                    value, .init(codingPath: encoder.codingPath + [key], debugDescription: key == .headroom ? "Color headroom must be finite and at least 1" : "Expected a finite number"))
            }
        }

        switch self {
        case .stated(let color):
            let name = Self.named.first(where: { entry in entry.value == color })?.key
            switch (name, name == nil ? EffectContext.captured(color) : nil) {
            case (let name?, _):
                var container = encoder.singleValueContainer()
                try container.encode(name)
            case (nil, let value?): try Self.light(value.sRGB, headroom: value.headroom).encode(to: encoder)
            case (nil, nil): throw EncodingError.invalidValue(color, .init(codingPath: encoder.codingPath, debugDescription: "Capture this color in its drawing environment before saving"))
            }
        case .theme(let role):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(role, forKey: .theme)
        case .light(let rgba, let headroom):
            switch (rgba.indices.first { index in !rgba[index].isFinite }, headroom) {
            case (let index?, _):
                let path = headroom == nil ? encoder.codingPath : encoder.codingPath + [CodingKeys.light]
                throw EncodingError.invalidValue(rgba[index], .init(codingPath: path + [index.codingKey], debugDescription: "Expected a finite number"))
            case (nil, nil):
                var container = encoder.singleValueContainer()
                try container.encode(rgba)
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
            switch value.double.map(Float.init) {
            case let scalar? where scalar.isFinite: scalar
            default: throw malformed("Expected a finite number", at: location)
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
            case nil: try value[key.rawValue].map { value throws(DecodingError) in try number(value, at: path + [key]) }
            }
        }

        switch value {
        case .string(let name):
            switch Self.named.first(where: { entry in entry.key == name })?.value {
            case let color?: self = .stated(color)
            case nil: throw RenderingError.refused(.init(.unknown, at: DesignParts.path(for: path), stating: "Unknown color \(name)"))
            }
        case .array: self = try .light(light(value, at: path))
        case .object(let fields):
            func property(_ key: CodingKeys) -> JSONValue? { fields[key.rawValue] }
            switch (property(.theme), property(.mixed), property(.color), property(.light)) {
            case (let theme?, _, _, _):
                let role: SolvedColorScheme.Role? = if fields.count == 1, case .string(let name) = theme { .init(rawValue: name) } else { nil }
                self = try .theme(RenderingError.require(role, or: .refused(.init(.unknown, at: DesignParts.path(for: path + [CodingKeys.theme]), stating: "A theme color requires one role"))))
            case (nil, .array(let pair)?, nil, nil) where pair.count == 2:
                let operands = path + [CodingKeys.mixed]
                self = try .mixed(Self(pair[0], at: operands + [0.codingKey]), Self(pair[1], at: operands + [1.codingKey]), share: field(.share) ?? 0.5)
            case (nil, .some, nil, nil): throw malformed("A mix requires two colors", at: path + [CodingKeys.mixed])
            case (nil, nil, let color?, nil): self = try .faded(Self(color, at: path + [CodingKeys.color]), to: field(.opacity) ?? 1)
            case (nil, nil, nil, let stated?):
                switch try field(.headroom) {
                case let peak? where peak < 1: throw malformed("Color headroom must be at least 1", at: path + [CodingKeys.headroom])
                case let headroom: self = try .light(light(stated, at: path + [CodingKeys.light]), headroom: headroom)
                }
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
