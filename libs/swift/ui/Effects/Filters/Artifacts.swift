internal import CoreGraphics
internal import ImagingLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum PictureFunction: String, EffectFunction {
    case picture = "effect_image"
    case grade = "effect_grade"
    case gainMap = "effect_gain_decode"
    case edges = "effect_edge_matte"
    case deband = "effect_deband"
    case antialias = "effect_antialias"
    case hatching = "effect_hatching"
    case glitch = "effect_glitch"
    case mosaic = "effect_mosaic"
    case glyphs = "effect_glyph_mosaic"

    var name: String { "\(rawValue)_view" }

    var textureName: String? {
        switch self {
        case .picture, .grade, .gainMap, .edges, .deband, .antialias, .hatching, .glitch: rawValue
        case .mosaic, .glyphs: nil
        }
    }

    var usage: Shader.UsageType {
        switch self {
        case .picture, .grade, .gainMap, .hatching: .colorEffect
        case .edges, .deband, .antialias, .glitch, .mosaic, .glyphs: .layerEffect
        }
    }
}

@MemberwiseInit(.public) public struct Debanding: DrawnEffect {
    public var radius: EffectLength = .share(16 / 1080)
    public var threshold: Float = 2 / 255
    public var dither: Float = 1
    public var step: Float = 1 / 255

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let reach = min(max(0, frame.points(radius)), max(frame.bounds.width, frame.bounds.height))
        return EffectDraw(PictureFunction.deband, Deband(radius: Float(reach), threshold: threshold.held(), dither: dither.held(), step: step.held()), reach: .square(Float(reach)))
    }
}

@MemberwiseInit(.public) public struct EdgeAntialias: DrawnEffect {
    public var threshold: Float = 0.06
    public var searchLength: UInt8 = 12
    public var protection: Image? = nil

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let search = UInt32(max(1, Double(searchLength) * frame.budget.sampleScale))
        let record = Antialias(light: .init(), threshold: min(threshold.held(), 1), search: search, encoded: 0)
        return EffectDraw(PictureFunction.antialias, record, images: [protection], reach: .square(Float(search) * Float(frame.context.pixelLength)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate func held() -> Float { isFinite ? max(0, self) : 0 } }

extension SurfaceEffect where Self == Debanding { public static var deband: Self { Self() } }
extension SurfaceEffect where Self == EdgeAntialias { public static var edgeAntialias: Self { Self() } }
