internal import IdentifiedCollections
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import Synchronization
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelHit: Equatable, Sendable {
    public enum Face: Equatable, Sendable {
        case surface(slot: Int)
        case cut(plane: Int)
        case line
    }

    public let object: ModelObject.ID
    public let part: UInt32
    public let face: Face
    public let material: ModelMaterial.ID?
    public let position: SIMD3<Double>
    public let normal: SIMD3<Double>
}

private struct Look {
    let pose: CameraPose
    let width: Int
    let height: Int
    let corner: SIMD2<Double>
    let share: SIMD2<Double>

    init?(at place: SIMD2<Double>, from pose: CameraPose, across pixels: Int, width: Int, height: Int) throws(RenderingError) {
        switch try pose.lens.isRound {
        case false:
            let share = Double(pixels) / SIMD2(Double(width), Double(height))
            (self.pose, self.width, self.height, corner, self.share) = (pose, width, height, place - share / 2, share)
        case true:
            switch pose.looking(at: place, across: pixels, width: width, height: height) {
            case let look?: (self.pose, self.width, self.height, corner, share) = (look, 1, 1, .zero, .one)
            case nil: return nil
            }
        }
    }
}

private struct Sightline {
    private let start: SIMD3<Double>
    private let pose: CameraPose
    private let spread: Double
    let toward: SIMD3<Double>

    init(through look: Look, across pixels: Int) {
        let middle = look.pose.point(at: look.corner + look.share / 2, aspect: Double(look.width) / Double(look.height))
        let isParallel = look.pose.lens.isParallel
        pose = look.pose
        start = isParallel ? middle : look.pose.eye
        toward = isParallel ? look.pose.forward : simd_normalize(middle - look.pose.eye)
        spread = look.pose.lens.height * look.share.y / Double(pixels)
    }

    func depth(of place: SIMD3<Double>) -> Double { simd_dot(place - pose.eye, pose.forward) }

    func pixels(to place: SIMD3<Double>) -> Double {
        let offset = place - start
        let pixel = spread * (pose.lens.isParallel ? 1 : depth(of: place))
        return pixel > 0 ? simd_length(offset - toward * simd_dot(offset, toward)) / pixel : .infinity
    }

    func nearest(from first: SIMD3<Double>, to last: SIMD3<Double>) -> SIMD3<Double> {
        let (line, offset) = (last - first, first - start)
        let along = simd_dot(line, toward)
        let square = simd_length_squared(line) - along * along
        let share = square > 1e-12 * simd_length_squared(line) ? (along * simd_dot(toward, offset) - simd_dot(line, offset)) / square : 0
        return first + line * min(max(share, 0), 1)
    }
}

struct PickedSamples {
    struct Sample {
        let depth: Double
        let position: SIMD3<Float>
        let normal: SIMD3<Double>
        let identity: viewport_identity
    }

    static let density = 9

    let side: Int
    private let names: [UInt32?]
    private let depths: [Double]
    private let positions: [SIMD4<Float>]
    private let normals: [SIMD4<Float16>]
    private let identities: [SIMD2<UInt32>]

    init(of planes: SurfacePlanes, from pose: CameraPose, through camera: Camera) {
        let (positions, identities) = (planes.positions.map { texture in Self.texels(of: texture, SIMD4<Float>.zero) } ?? [], Self.texels(of: planes.identities, SIMD2<UInt32>.zero))
        side = planes.identities.width
        names = zip(positions, identities).map { position, identity in position.w > 0 ? identity.x : nil }
        depths = positions.map { position in position.w > 0 ? simd_dot(camera.world(simd_make_float3(position)) - pose.eye, pose.forward) : .infinity }
        normals = Self.texels(of: planes.normals, .zero)
        (self.positions, self.identities) = (positions, identities)
    }

    private static func texels<Value: BitwiseCopyable>(of texture: any MTLTexture, _ empty: Value) -> [Value] {
        var texels = [Value](repeating: empty, count: texture.width * texture.height)
        _ = texels.withUnsafeMutableBytes { bytes in
            unsafe bytes.baseAddress.map { start in
                unsafe texture.getBytes(
                    start, bytesPerRow: MemoryLayout<Value>.stride * texture.width, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            }
        }
        return texels
    }

    var nearest: Sample? {
        let center = names.count / 2
        let middle = SIMD2(side / 2, side / 2)
        func offset(_ index: Int) -> SIMD2<Int> { SIMD2(index % side, index / side) &- middle }
        let reach = side / 2 - Self.density
        let nearby = names.indices.filter { index in
            let step = offset(index)
            return names[index] != nil && names[index] != names[center] && depths[index] < depths[center] && abs(step.x) <= reach && abs(step.y) <= reach
        }
        let thin = Set(nearby.compactMap { index in names[index] }).filter { name in !fillsPixel(name) }
        let picked = nearby.filter { index in names[index].map(thin.contains) == true }.min { former, latter in
            let (one, other) = (offset(former), offset(latter))
            return (one &* one).wrappedSum() < (other &* other).wrappedSum()
        }
        let index = picked ?? center
        return names[index].map { _ in
            let normal = normals[index]
            return Sample(
                depth: depths[index], position: simd_make_float3(positions[index]), normal: SIMD3(Double(normal.x), Double(normal.y), Double(normal.z)),
                identity: viewport_identity_unpacked(identities[index]))
        }
    }

    private func fillsPixel(_ name: UInt32) -> Bool {
        let starts = 0...(side - Self.density)
        return starts.contains { row in
            starts.contains { column in
                (0..<(Self.density * Self.density)).allSatisfy { cell in
                    let place = (row + cell / Self.density) * side + column + cell % Self.density
                    return names[place] == name
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelScene {
    private static let rings = Mutex<[UInt64: FrameRing]>([:])

    private static func ring(on device: any MTLDevice) throws(RenderingError) -> FrameRing {
        try rings.withLock { rings throws(RenderingError) in
            switch rings[device.registryID] {
            case let ring? where !ring.needsReplacement: return ring
            case nil, .some:
                let ring = try FrameRing(device: device, depth: .double, label: "Viewport.Picking")
                rings[device.registryID] = ring
                return ring
            }
        }
    }

    @concurrent public func hits(
        at place: SIMD2<Double>, from pose: CameraPose, width: Int, height: Int, through style: ModelStyle = ModelStyle(), reach: Int = 2
    ) async throws(RenderingError) -> [ModelHit] {
        let pixels = 2 * max(0, reach) + 3
        let isInside = (0..<1).contains(place.x) && (0..<1).contains(place.y)
        return switch try isInside ? Look(at: place, from: pose, across: pixels, width: width, height: height) : nil {
        case let look?: try await hits(in: look, side: pixels * PickedSamples.density, through: style)
        case nil: []
        }
    }

    private func hits(in look: Look, side: Int, through style: ModelStyle) async throws(RenderingError) -> [ModelHit] {
        let pose = look.pose
        let region = VisibleRegion(pose, aspect: Double(look.width) / Double(look.height), window: (look.corner, look.corner + look.share), cut: style.section)
        let found = objects.elements.filter { object in
            let bounds = object.bounds
            return !object.isHidden && (region.shows(bounds) || object.fill != .empty && region.cuts(bounds))
        }
        let seen = ModelScene(IdentifiedArray(uniqueElements: found), materials: materials)
        switch seen.device {
        case let device?:
            let clear = SurfaceLayers.Subject(
                objects: Set(found.lazy.map(\.id).filter { id in style.layers.contains { layer in !layer.keepsSurfaces && layer.subject.holds(id) } }), keepsSurfaces: false)
            let bodies = try ModelBodies(seen, from: pose.origin(), naming: .slots, on: device)
            let draws = ModelDraws(bodies, shared: ModelShares(of: bodies, among: [clear]), in: region)
            let buffer = try device.buffer(copying: bodies.rows.span, label: "Viewport.PickedBodies")
            switch try Camera(pose, width: look.width, height: look.height, from: bodies, showing: draws).cropped(to: look.corner, size: look.share) {
            case nil: throw .unmet(.parameters)
            case let camera?:
                let planes = try [0, 1].map { _ throws(RenderingError) in
                    let positions = SurfacePlanes.descriptor(.rgba32Float, width: side, height: side, storage: .shared)
                    let textures = try (SurfacePlanes.descriptors(width: side, height: side, storage: .shared) + [positions]).map { descriptor throws(RenderingError) in
                        try device.texture(descriptor, label: "Viewport.Picked")
                    }
                    return SurfacePlanes(textures.dropLast(), positions: textures.last)
                }
                let submission = try await Self.ring(on: device).submit(label: "Viewport.Picking") { graph throws(RenderingError) in
                    bodies.numbering.reside(in: &graph)
                    let drawing = try ModelDrawing(draws, of: bodies, in: buffer, from: camera, cut: style.section, width: side, height: side)
                    try graph.encode([.plan(drawing.surfaces(draws.surfaces, into: planes[0])), .plan(drawing.surfaces(draws.layers[0], into: planes[1]))], label: "Viewport.Picking")
                }
                _ = try await submission.completion()
                let picked = planes.map { planes in PickedSamples(of: planes, from: pose, through: camera).nearest }
                let isClearNearer = picked[1]?.depth ?? .infinity < picked[0]?.depth ?? .infinity
                let solid = picked[0]?.depth ?? .infinity
                let line = style.lines?.drawsLoose == true ? Self.line(among: found, in: look, across: side / PickedSamples.density, within: region) : nil
                let drawn = line.flatMap { line in line.depth <= solid + 0.002 * abs(solid) ? line.hit : nil }
                let faces = [picked[0], isClearNearer ? picked[1] : nil].compactMap(\.self).compactMap { sample in
                    bodies.object(holding: sample.identity.object).map { object, part in Self.hit(object, part: part, sample.identity, at: camera.world(sample.position), facing: sample.normal) }
                }
                return [drawn].compactMap(\.self) + faces
            }
        case nil: return []
        }
    }

    private static func line(among objects: [ModelObject], in look: Look, across pixels: Int, within region: VisibleRegion) -> (hit: ModelHit, depth: Double)? {
        let sight = Sightline(through: look, across: pixels)
        let places = objects.filter { object in object.mesh.triangleCount == 0 }.flatMap { object in
            object.mesh.segments.map { segment in
                let (first, last) = (object.transform * SIMD4(segment.start, 1), object.transform * SIMD4(segment.end, 1))
                return (object: object, place: sight.nearest(from: simd_make_double3(first), to: simd_make_double3(last)))
            }
        }
        let nearest = places.filter { row in region.shows(BoundingBox([row.place])) }.map { row in (object: row.object, place: row.place, pixels: sight.pixels(to: row.place)) }.min { former, latter in
            former.pixels < latter.pixels
        }
        return nearest.flatMap { row in
            let hit = ModelHit(object: row.object.id, part: 0, face: .line, material: row.object.material(at: 0), position: row.place, normal: -sight.toward)
            return row.pixels <= Double(pixels) / 2 - 1 ? (hit: hit, depth: sight.depth(of: row.place)) : nil
        }
    }

    private static func hit(_ object: ModelObject, part: UInt32, _ identity: viewport_identity, at position: SIMD3<Double>, facing normal: SIMD3<Double>) -> ModelHit {
        let slot = Int(identity.material)
        return switch identity.cut {
        case 0: ModelHit(object: object.id, part: part, face: .surface(slot: slot), material: object.material(at: slot), position: position, normal: normal)
        case let cut: ModelHit(object: object.id, part: part, face: .cut(plane: Int(cut) - 1), material: object.cutMaterial ?? object.material(at: slot), position: position, normal: normal)
        }
    }
}
