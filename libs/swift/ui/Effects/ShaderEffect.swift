public import Color
public import CoreGraphics
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShaderEffect: InlineSurfaceEffect, UnkeptEffect {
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
    }

    @Init(.public, label: "_") private let function: ShaderFunction
    @Init(.public, default: Kind.color) private let kind: Kind
    @Init(.public, default: []) private let arguments: [Argument]
    public var dithersColor = false

    public var drivers: EffectDriver {
        let pointer: EffectDriver = arguments.contains(.pointer) ? [.hover, .drag] : []
        return arguments.contains(.time) ? pointer.union(.clock) : pointer
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let context = frame.context
        lazy var pointer = context.interaction.location()
        let values = arguments.map { argument -> Shader.Argument in
            switch argument {
            case .value(let value): value
            case .theme(let role): .color(context.themeColor(role))
            case .time: .float(context.time)
            case .pointer: .float2(pointer.x, pointer.y)
            case .pixelLength: .float(context.pixelLength)
            }
        }
        var shader = function.dynamicallyCall(withArguments: values)
        shader.dithersColor = dithersColor
        return switch kind {
        case .color: .color(shader)
        case .distortion(let offset): .distortion(shader, maxSampleOffset: offset)
        case .layer(let offset): .layer(shader, maxSampleOffset: offset)
        }
    }
}
