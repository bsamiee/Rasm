internal import Algorithms
internal import Darwin
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct LensFaces {
    private struct Side {
        let ahead: SIMD3<Double>
        let up: SIMD3<Double>

        func share(of sight: SIMD3<Double>) -> Double {
            let place = sight / simd_dot(sight, ahead)
            return max(abs(simd_dot(place, up)), abs(simd_dot(place, simd_cross(ahead, up))))
        }
    }

    private struct Sight {
        let direction: SIMD3<Double>
        let ahead: SIMD3<Double>
        let isMiddle: Bool
        let step: Double?
    }

    private static let cells = 24
    private static let nearby = 0.7

    let poses: [CameraPose]
    let size: Int
    let scale: Double

    init(around pose: CameraPose, width: Int, height: Int, neighbors: Double) {
        let (right, up, forward) = (pose.right, pose.up, pose.forward)
        let sides = [
            Side(ahead: forward, up: up), Side(ahead: -forward, up: up), Side(ahead: right, up: up), Side(ahead: -right, up: up), Side(ahead: up, up: -forward), Side(ahead: -up, up: forward)
        ]
        let axes = sides.map(\.ahead)
        let sights = product(0...Self.cells, 0...Self.cells).compactMap { row, column -> Sight? in
            let place = SIMD2(Double(column), Double(row)) / Double(Self.cells)
            return pose.direction(at: place, aspect: Double(width) / Double(height)).map { direction in
                let ahead = axes.reduce(forward) { held, axis in simd_dot(direction, axis) > simd_dot(direction, held) ? axis : held }
                return Sight(
                    direction: direction, ahead: ahead, isMiddle: 2 * row == Self.cells && 2 * column == Self.cells, step: pose.step(at: place, across: ahead, width: width, height: height))
            }
        }
        let seen = sides.filter { side in sights.contains { sight in simd_dot(sight.direction, side.ahead) >= Self.nearby * simd_dot(sight.direction, sight.ahead) } }
        let farthest: Double = seen.count == 1 ? sights.map { sight in seen[0].share(of: sight.direction) }.reduce(0, max) : 1
        let reach = min(1, 1.05 * farthest)
        let finest = sights.compactMap(\.step).min() ?? 2 / Double(max(width, height))
        let middle = sights.first(where: \.isMiddle).flatMap(\.step) ?? finest
        let side = min(2 * reach / finest, 1.25 * Double(max(width, height))).rounded(.up)
        let scale = 2 * reach / side / middle
        let margin = min(side / 4, neighbors / scale + 2).rounded(.up)
        let lens = CameraLens.perspective(height: 2 * atan(reach * (side + 2 * margin) / side))
        poses = seen.compactMap { side in CameraPose(eye: pose.eye, target: pose.eye + side.ahead * pose.distance, up: side.up, lens: lens) }
        size = Int(side + 2 * margin)
        self.scale = scale
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CameraLens {
    var isRound: Bool {
        get throws(RenderingError) {
            switch (isFlat, isParallel) {
            case (true, _): false
            case (false, false): true
            case (false, true): throw .refused(RenderingError.Refusal(.unsupported, at: "lens", stating: "A parallel view cannot be bent by its lens"))
            }
        }
    }
}

extension CameraPose {
    func step(at place: SIMD2<Double>, across ahead: SIMD3<Double>, width: Int, height: Int) -> Double? {
        let aspect = Double(width) / Double(height)
        func point(_ place: SIMD2<Double>) -> SIMD3<Double>? { direction(at: place, aspect: aspect).map { sight in sight / simd_dot(sight, ahead) } }
        let inward: SIMD2<Double> = SIMD2(place.x < 0.5 ? 1 : -1, place.y < 0.5 ? 1 : -1)
        let offsets: [SIMD2<Double>] = [SIMD2(inward.x / Double(width), 0), SIMD2(0, inward.y / Double(height))]
        let steps = point(place).map { start in offsets.compactMap { offset in point(place + offset).map { beside in simd_distance(start, beside) } } }
        return steps.flatMap { steps in steps.count == 2 ? steps.max() : nil }
    }

    func looking(at place: SIMD2<Double>, across pixels: Int, width: Int, height: Int) -> CameraPose? {
        direction(at: place, aspect: Double(width) / Double(height)).flatMap { sight in
            step(at: place, across: sight, width: width, height: height).flatMap { step in
                CameraPose(eye: eye, target: eye + sight * distance, up: up, lens: .perspective(height: 2 * atan(Double(pixels) * step / 2)))
            }
        }
    }
}
