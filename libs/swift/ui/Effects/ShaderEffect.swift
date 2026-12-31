public import Color
public import CoreGraphics
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShaderEffect: InlineSurfaceEffect, UnkeptEffect {
    public enum Kind: Equatable, Sendable {
        case color
        case distortion(maxSampleOffset: CGSize)
        case layer(maxSampleOffset: CGSize)
    }

    public enum Argument: Equatable, Sendable {
        case value(Shader.Argument)
        case theme(SolvedColorScheme.Role)
        case time
        case pointer
        case pixelLength

        fileprivate func resolved(in context: EffectContext) -> Shader.Argument {
            switch self {
            case .value(let argument): argument
            case .theme(let role): .color(context.themeColor(role))
            case .time: .float(context.time)
            case .pointer: .float2(context.interaction.location().x, context.interaction.location().y)
            case .pixelLength: .float(context.pixelLength)
            }
        }

        fileprivate var drivers: EffectDriver {
            switch self {
            case .time: .clock
            case .pointer: [.hover, .drag]
            case .value, .theme, .pixelLength: []
            }
        }
    }

    private let function: ShaderFunction
    private let kind: Kind
    private let arguments: [Argument]

    public init(_ function: ShaderFunction, kind: Kind = .color, arguments: [Argument] = []) { (self.function, self.kind, self.arguments) = (function, kind, arguments) }

    public var drivers: EffectDriver { EffectDriver(arguments.map(\.drivers)) }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let shader = Shader(function: function, arguments: arguments.map { argument in argument.resolved(in: frame.context) })
        return switch kind {
        case .color: .color(shader)
        case .distortion(let offset): .distortion(shader, maxSampleOffset: offset)
        case .layer(let offset): .layer(shader, maxSampleOffset: offset)
        }
    }
}
