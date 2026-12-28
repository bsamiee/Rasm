internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct HalfSpace: Sendable {
    private let outward: SIMD3<Double>
    private let offset: Double

    init(outward: SIMD3<Double>, through point: SIMD3<Double>) { (self.outward, offset) = (outward, simd_dot(outward, point)) }

    func reaches(_ box: BoundingBox) -> Bool { box.span(along: outward).least <= offset }

    func isCrossed(by box: BoundingBox, within tolerance: Double) -> Bool {
        let span = box.span(along: outward)
        return span.least <= offset + tolerance && span.most >= offset - tolerance
    }
}

struct VisibleRegion: Sendable {
    static let whole = (least: SIMD2<Double>.zero, most: SIMD2<Double>.one)

    let planes: [HalfSpace]
    private let sides: [HalfSpace]
    private let removal: SectionRemoval
    private let tolerance: Double

    init(_ pose: CameraPose, aspect: Double, window: (least: SIMD2<Double>, most: SIMD2<Double>) = Self.whole, cut section: ModelSection) {
        let (least, most) = window
        let corners = [least, SIMD2(most.x, least.y), most, SIMD2(least.x, most.y)].map { place in pose.point(at: place, aspect: aspect) }
        let sides = zip(corners, corners.dropFirst() + corners.prefix(1)).map { start, end in
            let sight = pose.lens.isParallel ? pose.forward : start - pose.eye
            return HalfSpace(outward: simd_normalize(simd_cross(end - start, sight)), through: start)
        }
        self.sides = pose.lens.isParallel ? sides : sides + [HalfSpace(outward: -pose.forward, through: pose.eye)]
        planes = section.planes.map { plane in HalfSpace(outward: plane.normal, through: plane.origin) }
        (removal, tolerance) = (section.removal, Double(max(0, section.tolerance)))
    }

    func shows(_ box: BoundingBox) -> Bool {
        let isKept =
            switch removal {
            case .beyondAnyPlane: planes.allSatisfy { plane in plane.reaches(box) }
            case .beyondEveryPlane: planes.isEmpty || planes.contains { plane in plane.reaches(box) }
            }
        return isKept && sides.allSatisfy { side in side.reaches(box) }
    }

    func cuts(_ box: BoundingBox) -> Bool { planes.contains { plane in plane.isCrossed(by: box, within: tolerance) } }
}
