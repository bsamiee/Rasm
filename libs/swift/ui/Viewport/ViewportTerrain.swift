public import Effects
internal import Imaging
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import ViewportLayout
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public init(
        over heights: any MTLTexture, version: UInt64? = nil, cell: SIMD2<Double>, rise: Float = 1, width: Int, height: Int, pixel: Float = 1, graph: inout PassGraph
    ) throws(RenderingError) {
        let span: SIMD2<Double> = cell * SIMD2(Double(heights.width), Double(heights.height))
        let middle: SIMD3<Double> = SIMD3(span.x, -span.y, 0) / 2
        let pose = CameraPose(eye: middle + SIMD3(0, 0, span.max()), target: middle, up: SIMD3(0, 1, 0), lens: .parallel(height: span.y))
        switch pose.flatMap({ pose in Camera(pose, aspect: span.x / span.y) }) {
        case nil: throw .unmet(.parameters)
        case let camera?:
            let planes = try [MTLPixelFormat.rgba32Float, .rgba16Float].map { format throws(RenderingError) in
                try Self.plane(format, SIMD2(width, height), label: "Viewport.Terrain", graph: &graph)
            }
            let ground = viewport_terrain(
                camera: try camera.view(width: width, height: height), plane: ViewportPlane.ground.record(from: camera.origin), cell: SIMD2<Float>(cell), rise: rise, steps: 1, identity: viewport_identity())
            let (columns, rows) = (UInt32(heights.width), UInt32(heights.height))
            let writing: [viewport_terrain_role: Pass.Plan.Resource] = [.positions: .texture(planes[0]), .normals: .texture(planes[1])]
            try graph.encode(
                Pass.Plan(size: SIMD2(width, height), reading: [viewport_terrain_role.heights: .texture(heights, version: version)], writing: writing, library: Self.library) {
                    request, storage, size, refusal in
                    unsafe withUnsafePointer(to: viewport_terrain_view(suns: nil, terrain: ground, exposure: .standard, columns: columns, rows: rows, mapped: 1)) { view in
                        unsafe viewport_terrain_plan(view, request, storage, size, refusal)
                    }
                })
            self.init(points: .positions(planes[0]), normals: planes[1], camera: camera, pixel: pixel)
        }
    }

    public func hillshaded(
        in colors: ColorScale, by lights: [(toward: SIMD3<Float>, weight: Float)], ambient: Float = 0.25, strength: Float = 1, aspect: Float = 0.25, into picture: any MTLTexture,
        resolving context: EffectContext = .idle, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let shone = try lights.filter { light in light.weight > 0 }.map { light throws(RenderingError) -> (toward: SIMD3<Float>, weight: Float) in (toward: try packed_float3(light.toward).unit().vector, weight: light.weight) }
        let whole: Float = shone.reduce(0) { sum, light in sum + light.weight }
        let flat: Float = shone.reduce(0) { sum, light in
            let facing: Float = max(light.toward.z, 0)
            return sum + light.weight * facing
        }
        let lit: Float = 1 - min(max(ambient, 0), 1)
        let depth: Float = min(max(strength, 0), 1) * lit
        let level: Float = whole > 0 ? 1 - depth + depth * flat / whole : 1
        let lamps = shone.map { light in shading_light.distant(toward: light.toward, irradiance: SIMD3(repeating: light.weight / whole)) }
        let shade = viewport_measure.standard.with { measure in (measure.reading, measure.ambient, measure.aspect) = (.light, 1e-6, aspect) }
        let light = try Self.plane(.rg32Float, SIMD2(picture.width, picture.height), label: "Viewport.Shade", graph: &graph)
        return [.plan(try measured(shade, under: lamps, into: light))]
            + (try colored(by: .standard, in: colors, lit: (picture: light, levels: SIMD2(1 - depth, level)), into: picture, resolving: context, graph: &graph))
    }
}
