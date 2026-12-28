internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
public import ShadingLayout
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

extension viewport_marks: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

// --- [PRESETS] -------------------------------------------------------------------------

extension viewport_marks {
    public static let drawn = Self(
        camera: .init(), frame: viewport_plane(origin: .init(), across: packed_float3(x: 1, y: 0, z: 0), up: packed_float3(x: 0, y: 1, z: 0)), paper: .model, pixel: 1, unit: 1e-6, least: 6, growth: 2,
        steps: .infinity, aspect: 0.2, sharpness: 0, softness: 0, weights: packed_float3(x: 0.2126, y: 0.7152, z: 0.0722), tone: SIMD2(1, 0), gamma: 1, ground: SIMD4(0.96, 0.94, 0.9, 1),
        outline: .zero, outline_width: 0, reach: .infinity, count: 0, seed: 0)

    public static let hidden: Self = {
        var marks = Self.drawn
        (marks.tone, marks.ground, marks.outline_width) = (SIMD2(0, 0), .zero, 2)
        return marks
    }()

    public static let grid: Self = {
        var marks = Self.drawn
        (marks.paper, marks.unit, marks.least, marks.growth, marks.ground, marks.reach) = (.ground, 1, 4, 10, .zero, 100)
        return marks
    }()
}

extension SurfaceMarks.Row {
    public static func hatch(angle: Float, wander: Float, width: Float, crossingFrom onset: Float, over softness: Float, ink: SIMD4<Float>) -> [Self] {
        let first = hatch_family.lines.with { family in (family.angle, family.wander, family.marks.width) = (angle, wander, width) }
        let second = first.with { family in (family.angle, family.marks.onset, family.marks.full) = (angle + .pi / 2, onset, onset + softness) }
        return [Self(first, ink: ink), Self(second, ink: ink)]
    }

    public static func dots(angle: Float = 0, diameter: Float, ink: SIMD4<Float>) -> [Self] { [Self(.dots.with { family in (family.angle, family.marks.width) = (angle, diameter) }, ink: ink)] }

    public static func grid(every major: Float, minor: SIMD4<Float>, heavy: SIMD4<Float>, horizontal: SIMD4<Float>, vertical: SIMD4<Float>, width: Float, heavyWidth: Float) -> [Self] {
        let alone: Float = 0x1p20
        return [(Float(1), width, minor, minor), (major, heavyWidth, heavy, heavy), (alone, heavyWidth, horizontal, vertical)].flatMap { spacing, pen, across, up in
            [(Float(0), across), (.pi / 2, up)].map { angle, ink in Self(.lines.with { family in (family.angle, family.spacing, family.pen) = (angle, spacing, pen) }, ink: ink) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_plane {
    fileprivate var sheet: viewport_sheet {
        viewport_sheet(
            origin: (Double(origin.x), Double(origin.y), Double(origin.z)), across: (Double(across.x), Double(across.y), Double(across.z)), up: (Double(up.x), Double(up.y), Double(up.z)))
    }
}

extension SurfaceMarks {
    func plan(over surface: SurfacePicture, toned light: (any MTLTexture)?, into ink: any MTLTexture) throws(RenderingError) -> Pass.Plan? {
        let camera = surface.camera
        let drawn = rows.compactMap { row in
            (row.material.map(surface.number) ?? viewport_every_surface).map { material in
                viewport_mark(family: row.family, ink: row.ink, material: material, cut: row.faces.number)
            }
        }
        let sheets = [plane?.sheet ?? record.frame.sheet] + surface.cuts.map(\.sheet)
        let (scene, visible) = ((camera.origin.x, camera.origin.y, camera.origin.z), camera.visibleHeight ?? 0)
        var marks = record
        (marks.camera, marks.pixel, marks.count) = (try camera.view(of: ink), surface.pixel, UInt32(clamping: drawn.count))
        marks.weights = tone.measure == nil ? record.weights : packed_float3(x: 1, y: 0, z: 0)
        return drawn.isEmpty
            ? nil
            : Pass.Plan(reading: surface.reading([SurfaceRole(viewport_mark_role.tone): light]), writing: [SurfaceRole(viewport_mark_role.picture): .texture(ink)], library: SurfacePicture.library) {
                [marks] request, storage, size, refusal in
                unsafe drawn.withUnsafeBufferPointer { rows in
                    unsafe sheets.withUnsafeBufferPointer { sheets in
                        let marking = unsafe viewport_marking(
                            marks: marks, rows: rows.baseAddress.unsafelyUnwrapped, sheets: sheets.baseAddress, scene: scene, visible: visible, sheet_count: UInt32(sheets.count), reserved: 0)
                        return unsafe withUnsafePointer(to: marking) { marking in unsafe viewport_mark_plan(marking, request, storage, size, refusal) }
                    }
                }
            }
    }
}
