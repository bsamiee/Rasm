internal import Algorithms
internal import IdentifiedCollections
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
    let surfaces: [viewport_batch]
    let layers: [[viewport_batch]]
    let visible: [UInt32]

    init(_ bodies: ModelBodies, shared shares: ModelShares, in region: VisibleRegion) {
        let (order, owners) = (bodies.numbering.order, bodies.numbering.owners)
        let visible = order.filter { row in region.shows(bodies.bounds[Int(row)]) }
        let solids = region.planes.isEmpty ? [] : visible.filter { row in bodies.rows[Int(row)].fill == .solid && region.cuts(bodies.bounds[Int(row)]) }
        let curves = region.planes.isEmpty ? [] : order.filter { row in [.enclosed, .below].contains(bodies.rows[Int(row)].fill) && region.cuts(bodies.bounds[Int(row)]) }
        let lists = [visible.filter { row in shares.surfaces[owners[Int(row)]] }, solids, curves] + shares.layers.map { holds in visible.filter { row in holds[owners[Int(row)]] } }
        let starts = lists.map(\.count).reductions(0, +)
        func batches(_ list: Int, _ work: viewport_batch_flags) -> [viewport_batch] {
            lists[list].chunked(on: { row in ModelBodies.room(for: Int(bodies.rows[Int(row)].count)) }).map { room, run in
                viewport_batch(first: UInt32(starts[list] + run.startIndex), count: UInt32(run.count), triangles: UInt32(room), work: work)
            }
        }
        (shown, self.visible) = (lists.flatMap(\.self), visible)
        surfaces = batches(0, .faces) + batches(1, .solids) + batches(2, .curves)
        layers = shares.layers.indices.map { layer in batches(3 + layer, .faces) }
    }
}
