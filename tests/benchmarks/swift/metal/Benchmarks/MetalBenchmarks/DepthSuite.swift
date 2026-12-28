internal import Effects
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let relights = [2, 8].map { count in
    EffectCase(["lights": "\(count)"], answer: changes(light: 0.2...6, detail: 0.2...6, touched: 0.8...1, balance: nil)) { surfaces throws(RenderingError) in
        let lamps = (0..<count).map { index in
            let angle = Float(index) * 2 * .pi / Float(count)
            return Relighting_lamp(
                place: .init(x: cos(angle), y: sin(angle), z: 0.7), range: 0, radiance: .init(x: 0.9, y: 0.85, z: 0.8), angular_radius: 0.08, shadow_distance: 0.5, rim: 0.2)
        }
        return try Relight(
            depth: surfaces.depth().texture, camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lamps: lamps, level: SIMD3(repeating: 0.35), discontinuity: 0.02,
            roughness: 0.4)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerDepth() { registerEffects(relights) }
