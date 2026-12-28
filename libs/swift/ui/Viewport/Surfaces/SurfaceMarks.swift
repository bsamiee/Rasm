internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
public import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceMarks: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case full
        case picture
        case measured(SurfaceMeasure)

        var measure: SurfaceMeasure? {
            switch self {
            case .full, .picture: nil
            case .measured(let measure): measure
            }
        }
    }

    public enum Faces: Equatable, Sendable {
        case all
        case uncut
        case cut(by: Int)

        fileprivate var number: UInt32 {
            switch self {
            case .all: viewport_every_surface
            case .uncut: 0
            case .cut(let plane): UInt32(clamping: plane) + 1
            }
        }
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

// --- [PRESETS] -------------------------------------------------------------------------

extension SurfaceMarks.Row {
    public static func hatch(angle: Angle, wander: Float, width: Float, crossingFrom onset: Float, over softness: Float, ink: SIMD4<Float>) -> [Self] {
        let first = hatch_family.lines.with { family in (family.angle, family.wander, family.marks.width) = (Float(angle.radians), wander, width) }
        let second = first.with { family in (family.angle, family.marks.onset, family.marks.full) = (first.angle + .pi / 2, onset, onset + softness) }
        return [Self(first, ink: ink), Self(second, ink: ink)]
    }

    public static func dots(angle: Angle = .zero, diameter: Float, ink: SIMD4<Float>) -> [Self] {
        [Self(.dots.with { family in (family.angle, family.marks.width) = (Float(angle.radians), diameter) }, ink: ink)]
    }

    public static func grid(every major: Float, minor: SIMD4<Float>, heavy: SIMD4<Float>, horizontal: SIMD4<Float>, vertical: SIMD4<Float>, width: Float, heavyWidth: Float) -> [Self] {
        let rows: [(spacing: Float, pen: Float, across: SIMD4<Float>, up: SIMD4<Float>)] = [(1, width, minor, minor), (major, heavyWidth, heavy, heavy), (0x1p20, heavyWidth, horizontal, vertical)]
        return rows.flatMap { row -> [Self] in
            let ways: [(angle: Float, ink: SIMD4<Float>)] = [(0, row.across), (.pi / 2, row.up)]
            return ways.map { way in Self(.lines.with { family in (family.angle, family.spacing, family.pen) = (way.angle, row.spacing, row.pen) }, ink: way.ink) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_plane {
    fileprivate var sheet: viewport_sheet {
        viewport_sheet(origin: (Double(origin.x), Double(origin.y), Double(origin.z)), across: (Double(across.x), Double(across.y), Double(across.z)), up: (Double(up.x), Double(up.y), Double(up.z)))
    }
}

extension SurfaceMarks {
    var refusals: [RenderingError.Refusal] { record.refusals + rows.flatMap(\.family.refusals) }

    func plan(over surface: SurfacePicture, toned light: (any MTLTexture)?, into ink: any MTLTexture) throws(RenderingError) -> Pass.Plan? {
        let camera = surface.camera
        let drawn = rows.compactMap { row in
            (row.material.map(surface.number) ?? viewport_every_surface).map { material in viewport_mark(family: row.family.held, ink: row.ink, material: material, cut: row.faces.number) }
        }
        let sheets = [plane?.sheet ?? record.frame.sheet] + surface.cuts.map(\.sheet)
        let (scene, visible) = ((camera.origin.x, camera.origin.y, camera.origin.z), camera.visibleHeight ?? 0)
        let whole = try camera.whole(of: ink)
        var marks = record.held
        (marks.camera, marks.pixel, marks.count) = (try camera.view(of: ink), surface.pixel, UInt32(clamping: drawn.count))
        marks.weights = tone.measure == nil ? record.weights : packed_float3(x: 1, y: 0, z: 0)
        return drawn.isEmpty
            ? nil
            : Pass.Plan(reading: surface.reading([SurfaceRole(viewport_mark_role.tone): light]), writing: [SurfaceRole(viewport_mark_role.picture): .texture(ink)], library: SurfacePicture.library) {
                [marks] request, storage, size, refusal in
                drawn.withUnsafeBufferPointer { rows in
                    sheets.withUnsafeBufferPointer { sheets in
                        let marking = unsafe viewport_marking(
                            marks: marks, rows: rows.baseAddress.unsafelyUnwrapped, sheets: sheets.baseAddress, whole: whole, scene: scene, visible: visible, sheet_count: UInt32(sheets.count),
                            reserved: 0)
                        return withUnsafePointer(to: marking) { marking in unsafe viewport_mark_plan(marking, request, storage, size, refusal) }
                    }
                }
            }
    }
}
