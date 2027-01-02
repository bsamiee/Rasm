internal import Containers
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct OverlayLighting: Equatable, Sendable {
    public static let glass: LayerSurface = {
        let depth: EffectLength = 6
        let height: Float = 0.8
        let diagonal = ((1 - height * height) / 2).squareRoot()
        let key = LayerLamp.key.with { $0.placement = .distant(toward: SIMD3(diagonal, diagonal, height)) }
        return LayerSurface(
            profile: LayerProfile(rise: depth, width: .share(0.125), cornerShare: 1), material: .glass(roughness: 0.24, dispersion: 0), backing: LayerBacking(thickness: depth),
            lighting: LayerLighting(lamps: [key]))
    }()

    public var angleDegrees: Float? = nil
    public var ambient: Float? = nil
    public var surface: LayerSurface? = nil

    private var azimuth: Angle? { angleDegrees.flatMap { $0.isFinite ? .degrees(Double($0)) : nil } }
    private var intensity: Float? { ambient.flatMap { $0.isFinite ? max(0, $0) : nil } }
    private var lighting: LayerLighting { (surface ?? Self.glass).lighting ?? LayerLighting() }
    public var angle: Angle { azimuth ?? lighting.azimuth ?? Self.glass.lighting?.azimuth ?? .zero }

    public func shade(or standard: Float) -> Float { intensity?.unitClamped ?? standard }

    public func glass(thickness: Float?, strength: Float) -> LayerSurface? {
        var glass = surface ?? Self.glass
        switch thickness {
        case let depth? where !depth.isFinite || depth <= 0: return nil
        case .some, nil:
            let depth = thickness.map { EffectLength.points(Double($0)) }
            glass.profile.rise = depth ?? glass.profile.rise
            glass.backing.thickness = depth ?? glass.backing.thickness
        }
        var light = lighting
        light.room.intensity = intensity ?? light.room.intensity
        glass.lighting = light.adjusted(azimuth: azimuth, intensityScale: strength)
        return glass
    }
}
