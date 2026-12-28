internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceTexture: Sendable {
    @Init(label: "_") public var picture: any MTLTexture
    public var version: UInt64? = nil
    public var map: viewport_texture_map = .color
    public var tile: Double
    public var material: Int? = nil
    public var plane: ModelPlane? = nil
    public var turn: Angle = .zero
    public var sharpness: Float = 4
    public var shifting: Float = 1
    public var turning: Float? = nil
    public var blend: Float = 2
    public var relief: Float = 1
    public var seed: UInt32 = 0

    var refusals: [RenderingError.Refusal] { record.refusals }

    fileprivate var record: viewport_texture {
        viewport_texture(
            camera: .init(), frame: .init(), tile: Float(tile), turn: Float(turn.radians), sharpness: sharpness, shifting: shifting, turning: turning ?? shifting, blend: blend, relief: relief,
            material: 0, map: map, seed: seed)
    }

    fileprivate var isRaised: Bool {
        switch map {
        case .color, .opaque: false
        case .normal, .signed_normal: true
        }
    }
}

extension SurfaceTexture: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.picture === rhs.picture && (lhs.version, lhs.map, lhs.tile, lhs.material, lhs.plane, lhs.turn) == (rhs.version, rhs.map, rhs.tile, rhs.material, rhs.plane, rhs.turn)
            && (lhs.sharpness, lhs.shifting, lhs.turning, lhs.blend, lhs.relief, lhs.seed) == (rhs.sharpness, rhs.shifting, rhs.turning, rhs.blend, rhs.relief, rhs.seed)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePicture {
    public func textured(_ textures: some Collection<SurfaceTexture>, graph: inout PassGraph) throws(RenderingError) -> Self {
        switch textures.first {
        case nil: self
        case let texture?: try textured(texture, graph: &graph).textured(textures.dropFirst(), graph: &graph)
        }
    }

    private func textured(_ texture: SurfaceTexture, graph: inout PassGraph) throws(RenderingError) -> Self {
        switch texture.material.map(number) ?? viewport_every_surface {
        case nil: return self
        case let material?:
            let laid = try plane(.rgba16Float, "Viewport.Texture", graph: &graph)
            try graph.encode(plan(laying: texture, on: material, into: laid))
            var surface = self
            (surface.normals, surface.color) = texture.isRaised ? (laid, color) : (normals, laid)
            return surface
        }
    }

    private func plan(laying texture: SurfaceTexture, on material: UInt32, into laid: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let upright = viewport_sheet(origin: (0, 0, 0), across: (1, 0, 0), up: (0, 0, 1))
        var record = texture.record.held
        (record.camera, record.material) = (try camera.view(of: laid), material)
        let own: [SurfaceRole: Pass.Plan.Resource?] = [
            SurfaceRole(viewport_texture_role.picture): .texture(texture.picture, version: texture.version),
            SurfaceRole(viewport_texture_role.under): texture.isRaised ? nil : color.map { color in .texture(color) }
        ]
        return Pass.Plan(
            unsafe viewport_texture_plan,
            viewport_texturing(
                texture: record, sheet: texture.plane?.sheet ?? upright, scene: (camera.origin.x, camera.origin.y, camera.origin.z), columns: UInt32(texture.picture.width),
                rows: UInt32(texture.picture.height)), size: SIMD2(laid.width, laid.height), reading: reading().merging(own) { _, own in own },
            writing: [SurfaceRole(viewport_texture_role.result): .texture(laid)], library: Self.library)
    }
}
