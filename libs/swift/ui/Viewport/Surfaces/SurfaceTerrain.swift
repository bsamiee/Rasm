internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceTerrain: Sendable {
    @Init(label: "_") public var heights: any MTLTexture
    public var version: UInt64? = nil
    public var plane: ModelPlane
    public var cell: SIMD2<Double>
    public var rise: Float = 1
    public var steps: Int = 192
    public var object: UInt32 = 0
    public var material: UInt32 = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceTerrain {
    public func surface(from camera: Camera? = nil, width: Int, height: Int, pixel: Float = 1, graph: inout PassGraph) throws(RenderingError) -> SurfacePicture {
        let planes = try [MTLPixelFormat.rgba32Float, .rgba16Float, .rg32Uint].map { format throws(RenderingError) in
            try graph.texture(SurfacePlanes.descriptor(format, width: width, height: height, usage: [.shaderRead, .shaderWrite]), label: "Viewport.Terrain")
        }
        try graph.encode(plan(from: camera, writing: [.positions: planes[0], .normals: planes[1], .identities: planes[2]]))
        return SurfacePicture(points: .positions(planes[0]), normals: planes[1], identities: planes[2], camera: try eye(camera), pixel: pixel)
    }

    public func plan(
        from camera: Camera? = nil, lit exposure: SurfaceExposure? = nil, turn: Int = 0, reading given: [viewport_terrain_role: any MTLTexture] = [:],
        writing results: [viewport_terrain_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let target =
            switch results.values.first {
            case let target?: target
            case nil: throw RenderingError.unmet(.requiredInput)
            }
        let seen = try eye(camera)
        let view = try seen.view(of: target)
        let ground = viewport_terrain(
            camera: view, plane: plane.record(from: seen.origin), cell: SIMD2<Float>(cell), rise: rise, steps: UInt32(clamping: steps), identity: viewport_identity(object: object, material: material, cut: 0))
        let (light, suns) = try exposure.map { exposure throws(RenderingError) in try exposure.turn(turn, from: view) } ?? (.standard, [])
        let (columns, rows, mapped) = (UInt32(heights.width), UInt32(heights.height), UInt32(camera == nil ? 1 : 0))
        let stored: [viewport_terrain_role: Pass.Plan.Resource?] = [.heights: .texture(heights, version: version)]
        let reading = stored.merging(given.mapValues { texture in .texture(texture) }) { heights, _ in heights }
        return Pass.Plan(size: SIMD2(target.width, target.height), reading: reading, writing: results.mapValues { texture in .texture(texture) }, library: SurfacePicture.library) {
            request, storage, size, refusal in
            suns.withUnsafeBufferPointer { suns in
                let stated = unsafe viewport_terrain_view(suns: suns.baseAddress, terrain: ground, exposure: light, columns: columns, rows: rows, mapped: mapped)
                return withUnsafePointer(to: stated) { stated in unsafe viewport_terrain_plan(stated, request, storage, size, refusal) }
            }
        }
    }

    private func eye(_ camera: Camera?) throws(RenderingError) -> Camera {
        switch camera {
        case let camera?: camera
        case nil: try overhead()
        }
    }

    public func overhead() throws(RenderingError) -> Camera {
        let (width, height) = (cell.x * Double(heights.width), cell.y * Double(heights.height))
        let middle = plane.origin + plane.across * (width / 2) - plane.up * (height / 2)
        let pose = CameraPose(eye: middle + plane.normal * max(width, height), target: middle, up: plane.up, lens: .parallel(height: height))
        return switch pose.flatMap({ pose in Camera(pose, aspect: width / height, from: plane.origin) }) {
        case let camera?: camera
        case nil: throw .unmet(.parameters)
        }
    }
}
