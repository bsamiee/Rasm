public import Effects
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceMarks: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case full
        case picture
        case measured(SurfaceMeasure)
    }

    public enum Faces: Equatable, Sendable {
        case all
        case uncut
        case cut(by: Int)
    }

    @MemberwiseInit(.public) public struct Row: Equatable, Sendable {
        @Init(label: "_") public var family: hatch_family
        public var ink: SIMD4<Float>
        public var material: Int? = nil
        public var faces: Faces = .all
    }

    @Init(label: "_") public var rows: [Row]
    public var record: viewport_marks = .drawn
    public var plane: ModelPlane? = nil
    public var tone: Tone = .picture
}

extension viewport_marks: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceMarks {
    func marks(numbering number: (Int) -> UInt32?) throws(RenderingError) -> [viewport_mark] {
        let limit = Int(viewport_most_marks)
        let marks = rows.compactMap { row in
            let material = row.material.map(number) ?? viewport_every_surface
            let cut: UInt32 =
                switch row.faces {
                case .all: viewport_every_surface
                case .uncut: 0
                case .cut(let plane): UInt32(clamping: plane) + 1
                }
            return material.map { material in viewport_mark(row.family, ink: row.ink, on: material, cut: cut) }
        }
        try RenderingError.require(marks.count <= limit, .capacity(marks.count, limit: limit))
        return marks
    }
}
