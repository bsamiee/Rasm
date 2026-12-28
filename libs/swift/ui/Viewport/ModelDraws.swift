internal import Algorithms
internal import IdentifiedCollections
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Rendering
internal import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct ModelShares: Sendable {
    let numbering: ModelNumbering
    let subjects: [SurfaceLayers.Subject]
    let surfaces: [Bool]
    let layers: [[Bool]]

    init(of bodies: ModelBodies, among subjects: [SurfaceLayers.Subject]) {
        let ids = bodies.scene.objects.ids
        (numbering, self.subjects) = (bodies.numbering, subjects)
        surfaces = ids.map { id in subjects.allSatisfy { subject in subject.keepsSurfaces || !subject.holds(id) } }
        layers = subjects.map { subject in ids.map(subject.holds) }
    }
}

struct ModelDraws: Sendable {
    let shown: [UInt32]
    let surfaces: Pass.Draw?
    let solids: Pass.Draw?
    let curves: Pass.Draw?
    let layers: [Pass.Draw?]
    let visible: [UInt32]

    init(_ bodies: ModelBodies, shared shares: ModelShares, in region: VisibleRegion) {
        let (order, owners) = (bodies.numbering.order, bodies.numbering.owners)
        let visible = order.filter { row in region.shows(bodies.bounds[Int(row)]) }
        let solids = region.planes.isEmpty ? [] : visible.filter { row in bodies.rows[Int(row)].fill == .solid && region.cuts(bodies.bounds[Int(row)]) }
        let curves = region.planes.isEmpty ? [] : order.filter { row in [.enclosed, .below].contains(bodies.rows[Int(row)].fill) && region.cuts(bodies.bounds[Int(row)]) }
        let lists = [visible.filter { row in shares.surfaces[owners[Int(row)]] }, solids, curves] + shares.layers.map { holds in visible.filter { row in holds[owners[Int(row)]] } }
        let starts = lists.map(\.count).reductions(0, +)
        func draw(_ list: Int, corners: Int = 3, copies: Int = 1) -> Pass.Draw? {
            let draws: [Pass.Draw] = lists[list].chunked(on: { row in ModelBodies.room(for: Int(bodies.rows[Int(row)].count)) }).map { room, run in
                .primitives(.triangle, vertexCount: corners * room, instances: copies * run.count, baseInstance: copies * (starts[list] + run.startIndex))
            }
            return draws.isEmpty ? nil : .batch(draws)
        }
        shown = lists.flatMap(\.self)
        surfaces = draw(0)
        self.solids = draw(1)
        self.curves = draw(2, corners: Int(viewport_section_curve_vertices), copies: region.planes.count)
        layers = shares.layers.indices.map { layer in draw(3 + layer) }
        self.visible = visible
    }
}
