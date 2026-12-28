internal import Encoding
internal import MemberwiseInit
internal import ParametersLayout
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct BackgroundCamera: Equatable, Sendable {
    public var direction: SIMD3<Float> = SIMD3(0, 0, 1)
    public var verticalFieldOfView: Angle = .degrees(50)

    public func parameters(width: Int, height: Int) -> shading_camera_pose {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let level = simd_cross(SIMD3(0, 1, 0), forward)
        let right = simd_length_squared(level) > 1e-8 ? simd_normalize(level) : SIMD3(1, 0, 0)
        let up = simd_cross(forward, right)
        let radians = simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)
        let window = Float(2 * tan(radians * 0.5))
        return shading_camera_pose(
            view_to_world: packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(-forward, 0), SIMD4(0, 0, 0, 1))),
            lens: shading_camera_lens(
                kind: .rectilinear, width: UInt32(max(1, width)), height: UInt32(max(1, height)), center: .zero, size: SIMD2(window * Float(width) / Float(max(1, height)), window), factor: 0,
                sweep: 0, panini: .zero, distortion: .init()))
    }
}
