internal import Encoding
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct BackgroundCamera: Equatable, Sendable {
    public var direction: SIMD3<Float> = SIMD3(0, 0, 1)
    public var verticalFieldOfView: Angle = .degrees(50)

    public func parameters(width: Int, height: Int) throws(RenderingError) -> shading_camera_pose {
        let length = simd_length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let level = simd_cross(SIMD3(0, 1, 0), forward)
        let right = simd_length_squared(level) > 1e-8 ? simd_normalize(level) : SIMD3(1, 0, 0)
        var lens = CameraLens.perspective(height: simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)).projection
        lens.width = try RenderingError.require(UInt32(exactly: max(0, width)).flatMap { width in width > 0 ? width : nil }, or: .unmet(.parameters))
        lens.height = try RenderingError.require(UInt32(exactly: max(0, height)).flatMap { height in height > 0 ? height : nil }, or: .unmet(.parameters))
        lens.size.x = lens.size.y * Float(width) / Float(height)
        return shading_camera_pose(
            view_to_world: packed_float4x4(rows: (SIMD4(right, 0), SIMD4(simd_cross(forward, right), 0), SIMD4(-forward, 0), SIMD4(0, 0, 0, 1))), lens: lens)
    }
}
