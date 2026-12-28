internal import Algorithms
internal import IdentifiedCollections
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct ModelBodies: Sendable {
    let scene: ModelScene
    let origin: SIMD3<Double>
    let numbering: ModelNumbering
    let colors: any MTLBuffer
    private(set) var rows: [viewport_body]
    private(set) var bounds: [BoundingBox]

    init(_ scene: ModelScene, from origin: SIMD3<Double>, naming: ModelNumbering.Naming = .materials, on device: any MTLDevice) throws(RenderingError) {
        self.init(scene, from: origin, numbering: try ModelNumbering(scene, naming: naming, after: nil, on: device), colors: try Self.colors(of: scene, on: device))
    }

    private init(_ scene: ModelScene, from origin: SIMD3<Double>, numbering: ModelNumbering, colors: any MTLBuffer) {
        let placed = zip(scene.objects, numbering.members).flatMap { object, member in Self.placed(object, as: member, from: origin) }
        (self.scene, self.origin, self.numbering, self.colors) = (scene, origin, numbering, colors)
        (rows, bounds) = (placed.map(\.row), placed.map(\.bounds))
    }

    static func room(for triangles: Int) -> Int {
        let step = 1 << max(0, Int.bitWidth - triangles.leadingZeroBitCount - 3)
        return (triangles + step - 1) / step * step
    }

    private static func colors(of scene: ModelScene, on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        let colors = scene.materials.map(\.color)
        return try device.buffer(copying: (colors.isEmpty ? [.one] : colors).span, label: "Viewport.Colors")
    }

    private static func placed(_ object: ModelObject, as member: ModelNumbering.Member, from origin: SIMD3<Double>) -> [(row: viewport_body, bounds: BoundingBox)] {
        zip(object.mesh.parts, member.cuts).map { part, cut in (row(of: object, as: member, showing: part, cut: cut, from: origin), part.bounds.transformed(by: object.transform)) }
    }

    private static func row(of object: ModelObject, as member: ModelNumbering.Member, showing part: SurfaceMesh.Part?, cut: UInt32, from origin: SIMD3<Double>) -> viewport_body {
        let (x, y, z, place) = (object.transform * object.mesh.placement).columns
        func axis(_ column: SIMD4<Double>) -> packed_float3 { packed_float3(SIMD3<Float>(simd_make_double3(column))) }
        let addresses = object.mesh.addresses(from: part?.triangles.lowerBound ?? 0)
        let filling: viewport_fill =
            switch (part, object.fill) {
            case (let part?, .enclosed): part.isClosed ? .solid : .enclosed
            case (.some, .below): .below
            case (nil, _), (.some, .empty): .none
            }
        return viewport_body(
            positions: addresses.positions, triangles: addresses.triangles, normals: addresses.normals, slots: addresses.slots, materials: member.materials, parts: part == nil ? addresses.parts : 0,
            colors: addresses.colors, x: axis(x), y: axis(y), z: axis(z), origin: axis(place - SIMD4(origin, 0)), object: member.firstPart + (part?.id ?? 0), material: member.material,
            cut_material: cut, precedence: member.rank, fill: filling, count: UInt32(part?.triangles.count ?? object.mesh.triangleCount))
    }

    // --- [EDGES]

    var isOutlined: Bool { scene.objects.contains { object in !object.isHidden && object.mesh.edgeCount > 0 } }

    var drawnEdgeCount: Int { scene.objects.lazy.map { object in object.isHidden ? 0 : object.mesh.drawnEdgeCount }.reduce(0, +) }

    func outline(of index: Int) -> viewport_body {
        let object = scene.objects[index]
        return Self.row(of: object, as: numbering.members[index], showing: nil, cut: object.cutMaterial.flatMap(scene.number) ?? UInt32(viewport_none), from: origin)
    }

    // --- [CHANGES]

    static func standing(_ held: Self?, for scene: ModelScene, from origin: SIMD3<Double>, on device: any MTLDevice) throws(RenderingError) -> Self {
        switch held {
        case let bodies?: try bodies.updated(to: scene, from: origin, on: device)
        case nil: try Self(scene, from: origin, on: device)
        }
    }

    private func updated(to scene: ModelScene, from origin: SIMD3<Double>, on device: any MTLDevice) throws(RenderingError) -> Self {
        switch self.scene == scene {
        case true: return self.origin == origin ? self : Self(scene, from: origin, numbering: numbering, colors: colors)
        case false:
            let colors = try self.scene.materials == scene.materials ? self.colors : Self.colors(of: scene, on: device)
            return switch Self.moved(from: self.scene, to: scene) {
            case let moved? where self.origin == origin: placing(moved, of: scene, colors: colors)
            case .some: Self(scene, from: origin, numbering: numbering, colors: colors)
            case nil: Self(scene, from: origin, numbering: try ModelNumbering(scene, naming: numbering.naming, after: numbering.meshes, on: device), colors: colors)
            }
        }
    }

    func moved(since earlier: Self) -> [Int]? { earlier.numbering == numbering && earlier.origin == origin ? Self.moved(from: earlier.scene, to: scene) : nil }

    func rows(changedSince earlier: Self?) -> Range<Int>? {
        let moved = earlier.flatMap { earlier in moved(since: earlier) }
        return switch (moved, moved?.first, moved?.last) {
        case (_, let first?, let last?):
            numbering.members[first].rows.lowerBound == numbering.members[last].rows.upperBound ? nil : numbering.members[first].rows.lowerBound..<numbering.members[last].rows.upperBound
        case (.some, _, _): nil
        case (nil, _, _): rows.isEmpty ? nil : rows.indices
        }
    }

    private static func moved(from earlier: ModelScene, to scene: ModelScene) -> [Int]? {
        switch earlier == scene {
        case true: return []
        case false:
            let (former, latter) = (earlier.objects.elements, scene.objects.elements)
            let isNumbered =
                former.count == latter.count && earlier.materials.ids == scene.materials.ids && zip(former, latter).allSatisfy { former, latter in latter.differsOnlyInPlace(from: former) }
            return isNumbered ? former.indices.filter { index in former[index].transform != latter[index].transform } : nil
        }
    }

    private func placing(_ moved: [Int], of scene: ModelScene, colors: any MTLBuffer) -> Self {
        var bodies = Self(scene: scene, origin: origin, numbering: numbering, colors: colors, rows: rows, bounds: bounds)
        moved.forEach { index in
            let member = numbering.members[index]
            let placed = Self.placed(scene.objects[index], as: member, from: origin)
            bodies.rows.replaceSubrange(member.rows, with: placed.lazy.map(\.row))
            bodies.bounds.replaceSubrange(member.rows, with: placed.lazy.map(\.bounds))
        }
        return bodies
    }

    private init(scene: ModelScene, origin: SIMD3<Double>, numbering: ModelNumbering, colors: any MTLBuffer, rows: [viewport_body], bounds: [BoundingBox]) {
        (self.scene, self.origin, self.numbering, self.colors, self.rows, self.bounds) = (scene, origin, numbering, colors, rows, bounds)
    }

    // --- [READING]

    func parts(of object: ModelObject.ID) -> Range<UInt32>? {
        scene.objects.index(id: object).map { index in
            let first = numbering.members[index].firstPart
            return first..<(first + UInt32(scene.objects[index].mesh.partCount))
        }
    }

    func object(holding part: UInt32) -> (object: ModelObject, part: UInt32)? {
        let index = numbering.members.partitioningIndex { member in member.firstPart > part } - 1
        return index < 0 ? nil : (scene.objects[index], part - numbering.members[index].firstPart)
    }
}
