internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BackgroundCamera: Equatable, Sendable {
    public var direction: SIMD3<Float> = SIMD3(0, 0, 1)
    public var verticalFieldOfView: Angle = .degrees(50)

    public func parameters(width: Int, height: Int) -> metal_camera_parameters {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let level = simd_cross(SIMD3(0, 1, 0), forward)
        let right = simd_length_squared(level) > 1e-8 ? simd_normalize(level) : SIMD3(1, 0, 0)
        let up = simd_cross(forward, right)
        let radians = simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)
        let window = Float(2 * tan(radians * 0.5))
        return metal_camera_parameters(
            view_to_world: metal_packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(-forward, 0), SIMD4(0, 0, 0, 1))),
            lens: metal_projection_parameters(
                kind: .rectilinear, upright: 1, width: UInt32(max(1, width)), height: UInt32(max(1, height)), across: .clamp, down: .clamp, center: .zero,
                size: SIMD2(window * Float(width) / Float(max(1, height)), window), has_distortion: 0, distortion: .init(), sweep: 0, focal_ratio: 0, panini: .zero, alpha: 0))
    }
}
