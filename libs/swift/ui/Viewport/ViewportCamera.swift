internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportCamera: Sendable {
    @Init(label: "_") public var camera: Camera
    public var pixel: Float = 1
    public var jitter: SIMD2<Float> = .zero
    public var tile: (origin: SIMD2<Int>, whole: SIMD2<Int>)? = nil

    public var origin: SIMD3<Double> { camera.origin }

    public struct Projection: Sendable {
        public let view: shading_camera_view
        public let origin: SIMD3<Double>
        private let axes: simd_double3x3
        private let eye: SIMD3<Double>

        fileprivate init(_ view: shading_camera_view, from origin: SIMD3<Double>) {
            let (right, up, back, eye) = view.camera.view_to_world.rows
            self.view = view
            self.origin = origin
            self.axes = simd_double3x3(simd_double(simd_make_float3(right)), simd_double(simd_make_float3(up)), simd_double(simd_make_float3(back)))
            self.eye = SIMD3<Double>(simd_make_float3(eye))
        }

        private func distance(_ point: SIMD3<Double>) -> Double {
            switch view.camera.lens.kind {
            case .rectilinear, .orthographic: -point.z
            case .fisheye, .equirectangular, .cylindrical, .panini: simd_length(point)
            }
        }

        private func pixel(for local: SIMD3<Double>) -> SIMD2<Float>? {
            let lens = view.camera.lens
            let facing = lens.kind == .orthographic ? SIMD3(local.x, local.y, -1) : local / simd_norm_inf(local)
            let pixel = shading_camera_image_point(lens, packed_float3(SIMD3<Float>(facing))) + view.jitter
            return pixel.isFinite ? pixel : nil
        }

        public func project(direction: SIMD3<Double>) -> SIMD2<Float>? {
            let scale = simd_norm_inf(direction)
            return view.camera.lens.kind != .orthographic && scale > 0 && scale.isFinite ? pixel(for: (direction / scale) * axes) : nil
        }

        public func project(_ point: SIMD3<Double>) -> (pixel: SIMD2<Float>, meters: Float, depth: Float)? {
            let local = (point - origin - eye) * axes
            let meters = Float(distance(local))
            let line = view.depth.reciprocal == 0 ? meters : 1 / meters
            let depth = (line - view.depth.offset) / view.depth.scale
            return meters.isFinite && depth.isFinite ? pixel(for: local).map { ($0, meters, depth) } : nil
        }

        private func sight(at pixel: SIMD2<Float>) -> (start: SIMD3<Double>, direction: SIMD3<Double>)? {
            let lens = view.camera.lens
            let sample = pixel - view.jitter
            let plane = shading_camera_unprojected(lens, sample)
            let direction = SIMD3<Double>(SIMD3<Float>(shading_camera_unit_heading(lens, plane)))
            let start = lens.kind == .orthographic ? SIMD3<Double>(SIMD3(plane, 0)) : .zero
            return sample.isFinite && direction.isFinite ? (start, direction) : nil
        }

        public func ray(at pixel: SIMD2<Float>, opening: SIMD2<Float> = .zero, sharp: Float = 0) -> (origin: SIMD3<Double>, direction: SIMD3<Double>)? {
            sight(at: pixel).flatMap { start, direction in
                let aside = SIMD3<Double>(SIMD3(opening, 0))
                let point = origin + (eye + axes * (start + aside))
                let toward = direction - aside * (Double(sharp) * distance(direction))
                let way = simd_normalize(axes * toward)
                return point.isFinite && way.isFinite ? (point, way) : nil
            }
        }

        public func unproject(_ pixel: SIMD2<Float>, meters: Float) -> SIMD3<Double>? {
            sight(at: pixel).flatMap { start, direction in
                let local = start.addingProduct(direction, Double(meters) / distance(direction))
                let point = origin + (eye + axes * local)
                return point.isFinite && (meters > 0 || view.camera.lens.kind == .orthographic) ? point : nil
            }
        }

        public func unproject(_ pixel: SIMD2<Float>, depth: Float) -> SIMD3<Double>? {
            let codec = view.depth
            let line = codec.offset.addingProduct(codec.scale, depth)
            let meters = codec.reciprocal == 0 ? line : 1 / line
            return depth != codec.empty && meters > 0 && meters < 1e9 ? unproject(pixel, meters: meters) : nil
        }
    }

    public func projection(over size: SIMD2<Int>) throws(RenderingError) -> Projection { try Projection(views(over: size).local, from: origin) }

    public func surface(at position: SIMD4<Float>) -> (point: SIMD3<Double>, coverage: Float)? {
        let point = origin + SIMD3<Double>(simd_make_float3(position))
        return position.w.isFinite && position.w > 0 && point.isFinite ? (point, min(position.w, 1)) : nil
    }

    static func depthTarget(over size: SIMD2<Int>) -> sending MTLTextureDescriptor { .plane(.depth32Float, over: size, usage: [.renderTarget, .shaderRead]) }

    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        try ViewportSurfaces.Points.positions(positions).requireGrid()
        let texture = try graph.texture(Self.depthTarget(over: positions.extent), label: "Viewport.Depth")
        return (texture, try depths(of: positions, into: texture))
    }

    func depths(of positions: any MTLTexture, into texture: any MTLTexture) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: EffectLibrary.planLibrary), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.texture(0): .texture(positions), .buffer(0): .value(try views(over: positions.extent).local)],
            state: RenderState(depthStencil: try positions.device.depthStencilState(.always, writes: true)))
        return .render(descriptor: descriptor, label: "Viewport.Depth") { draw }
    }

    public func views(over size: SIMD2<Int>, from place: SIMD3<Double>? = nil) throws(RenderingError) -> (local: shading_camera_view, whole: shading_camera_view) {
        let (origin, extent) = tile ?? (.zero, size)
        try RenderingError.require(pixel > 0 && pixel.isFinite && size.min() > 0 && size.max() <= Int(UInt32.max), .parameters)
        let placed = place == camera.origin ? camera : place.map(camera.measured) ?? camera
        let whole = try placed.view(width: extent.x, height: extent.y, jitter: jitter)
        try RenderingError.require(origin.min() >= 0 && all(origin .<= extent &- size), .region)
        let (start, span) = (SIMD2<Float>(origin), SIMD2<Float>(size))
        let exact = SIMD2<Int>(start) == origin && SIMD2<Int>(span) == size && SIMD2<Int>(SIMD2<Float>(extent)) == extent
        try RenderingError.require(exact && SIMD2<Double>(start + span / 2) == SIMD2<Double>(origin) + SIMD2<Double>(size) / 2, .region)
        let local = tile == nil ? whole : shading_camera_part(whole, SIMD4(lowHalf: start, highHalf: span), UInt32(size.x), UInt32(size.y))
        func resolves(_ view: shading_camera_view, at offset: SIMD2<Float>) -> Bool {
            let lens = view.camera.lens
            let pixels = SIMD2(Float(lens.width), Float(lens.height))
            let step = SIMD2<Float>.one.replacing(with: 0, where: span .== 1)
            let first = offset + 0.5
            let last = offset + (span - 0.5)
            func distinct(_ point: SIMD2<Float>, _ other: SIMD2<Float>) -> Bool {
                let sample = shading_camera_plane(lens, point - view.jitter)
                let neighbor = shading_camera_plane(lens, other - view.jitter)
                return sample.isFinite && neighbor.isFinite && all((span .== 1) .| (sample .!= neighbor))
            }
            return shading_camera_exists(lens) && (lens.size / pixels).isFinite && (pixels / lens.size).isFinite && distinct(first, offset + (step + 0.5))
                && distinct(last, offset + (span - step - 0.5))
        }
        try RenderingError.require(resolves(whole, at: start) && (tile == nil || resolves(local, at: .zero)), .region)
        return (local, whole)
    }
}
