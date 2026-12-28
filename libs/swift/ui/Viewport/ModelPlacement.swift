internal import Algorithms
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct ModelMember: Sendable {
    let object: ModelObject
    let firstPart: UInt32
    let firstMaterial: UInt32
    let rank: UInt32
    let bounds: BoundingBox

    var parts: Range<UInt32> { firstPart..<(firstPart + UInt32(object.mesh.partCount)) }
}

struct ModelBodies: Sendable {
    struct Run: Sendable {
        let mesh: SurfaceMesh
        let triangleCount: Int
        let filling: viewport_fill
        let first: Int
        let count: Int
    }

    fileprivate struct Share: Hashable {
        let mesh: ObjectIdentifier
        let part: UInt32?
        let filling: viewport_fill
    }

    fileprivate struct Piece {
        let share: Share
        let mesh: SurfaceMesh
        let triangleCount: Int
        let body: viewport_body
    }

    let buffer: any MTLBuffer
    let runs: [Run]

    fileprivate init(_ pieces: [Piece], label: String, on device: any MTLDevice) throws(RenderingError) {
        let shared = OrderedDictionary(grouping: pieces, by: \.share).values
        let bodies = shared.joined().map(\.body)
        buffer = try device.buffer(copying: (bodies.isEmpty ? [viewport_body()] : bodies).span, label: label)
        runs = zip(shared, shared.lazy.map(\.count).reductions(0, +)).compactMap { pieces, first in
            pieces.first.map { piece in Run(mesh: piece.mesh, triangleCount: piece.triangleCount, filling: piece.share.filling, first: first, count: pieces.count) }
        }
    }
}

struct ModelPlacement: Sendable {
    struct Contents: Equatable {
        let model: ModelRenderer
        let section: ModelSection
        let layers: [SurfaceLayers.Subject]
    }

    let contents: Contents
    let origin: SIMD3<Double>
    let surfaces: ModelBodies
    let cuts: ModelBodies
    let layers: [ModelBodies]

    init(_ contents: Contents, from origin: SIMD3<Double>) throws(RenderingError) {
        let device = contents.model.device
        let shown = contents.model.members.filter { member in !member.object.isHidden }
        let opaque = shown.filter { member in contents.layers.allSatisfy { layer in layer.keepsSurfaces || !layer.holds(member.object.id) } }
        (self.contents, self.origin) = (contents, origin)
        surfaces = try ModelBodies(opaque.map { member in member.whole(from: origin) }, label: "Viewport.Bodies", on: device)
        cuts = try ModelBodies(shown.flatMap { member in member.crossed(by: contents.section, from: origin) }, label: "Viewport.CutBodies", on: device)
        layers = try contents.layers.map { layer throws(RenderingError) in
            try ModelBodies(shown.filter { member in layer.holds(member.object.id) }.map { member in member.whole(from: origin) }, label: "Viewport.LayerBodies", on: device)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelMember {
    fileprivate func whole(from origin: SIMD3<Double>) -> ModelBodies.Piece {
        let mesh = object.mesh
        return ModelBodies.Piece(
            share: ModelBodies.Share(mesh: ObjectIdentifier(mesh.storage), part: nil, filling: .none), mesh: mesh, triangleCount: mesh.triangleCount,
            body: body(object: firstPart, cut: firstMaterial, filling: .none, from: origin))
    }

    fileprivate func crossed(by section: ModelSection, from origin: SIMD3<Double>) -> [ModelBodies.Piece] {
        let mesh = object.mesh
        let (x, y, z, place) = object.transform.columns
        let tolerance = Double(section.tolerance)
        let planes = section.planes.map { plane in
            let axis = SIMD3([x, y, z].map { column in simd_dot(simd_make_double3(column), plane.normal) })
            return (axis: axis, offset: simd_dot(simd_make_double3(place) - plane.origin, plane.normal))
        }
        return mesh.parts.filter { part in
            planes.contains { plane in
                let span = part.bounds.span(along: plane.axis)
                return span.least + plane.offset <= tolerance && span.most + plane.offset >= -tolerance
            }
        }.map { part in
            let filling: viewport_fill =
                switch (object.fill, part.isClosed) {
                case (.enclosed, true): .solid
                case (.enclosed, false): .enclosed
                case (.below, _): .below
                case (.empty, _): .none
                }
            let slot = min(max(0, object.cutSlot ?? part.slot), mesh.slotCount - 1)
            return ModelBodies.Piece(
                share: ModelBodies.Share(mesh: ObjectIdentifier(mesh.storage), part: part.id, filling: filling), mesh: mesh, triangleCount: part.triangles.count,
                body: body(readingFrom: part.triangles.lowerBound, object: firstPart + part.id, cut: firstMaterial + UInt32(slot), filling: filling, from: origin))
        }
    }

    private func body(readingFrom triangle: Int = 0, object number: UInt32, cut material: UInt32, filling: viewport_fill, from origin: SIMD3<Double>) -> viewport_body {
        let (x, y, z, place) = (object.transform * object.mesh.placement).columns
        let addresses = object.mesh.addresses(from: triangle)
        func axis(_ column: SIMD4<Double>) -> packed_float3 { packed_float3(SIMD3<Float>(simd_make_double3(column))) }
        return viewport_body(
            positions: addresses.positions, triangles: addresses.triangles, normals: addresses.normals, slots: addresses.slots, materials: 0, parts: addresses.parts, x: axis(x), y: axis(y),
            z: axis(z), origin: axis(place - SIMD4(origin, 0)), object: number, material: firstMaterial, cut_material: material, precedence: rank, fill: filling, reserved: 0)
    }
}
