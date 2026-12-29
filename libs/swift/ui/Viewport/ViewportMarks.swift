internal import Containers
internal import Effects
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI
public import ViewportLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

extension viewport_mark {
    public init(
        _ family: shading_hatch_family, ink: SIMD4<Float>, on material: UInt32 = viewport_every_surface, cut plane: UInt32 = viewport_every_surface, facing: viewport_facing = .any, sheet: UInt32 = 0
    ) { self.init(family: family, ink: ink, material: material, cut: plane, facing: facing, sheet: sheet) }

    public static func hatch(
        angle: Angle = .radians(0.5), wander: Float = 0.2, width: Float = 0.86, crossingFrom onset: Float = 0.2, over softness: Float = 0.2, ink: SIMD4<Float> = SIMD4(0.1, 0.1, 0.12, 1)
    ) -> [Self] {
        let first = shading_hatch_family.lines.with { family in (family.angle, family.wander, family.marks.width) = (Float(angle.radians), wander, width) }
        let second = first.with { family in (family.angle, family.marks.onset, family.marks.full) = (first.angle + .pi / 2, onset, onset + softness) }
        return [Self(first, ink: ink), Self(second, ink: ink)]
    }

    public static func dots(angle: Angle = .radians(0.5), diameter: Float = 1, ink: SIMD4<Float> = SIMD4(0.1, 0.1, 0.12, 1)) -> [Self] {
        [Self(.dots.with { family in (family.angle, family.marks.width) = (Float(angle.radians), diameter) }, ink: ink)]
    }

    public static func grid(
        heavyEvery count: Float = 10, minor: SIMD4<Float> = SIMD4(0.4, 0.4, 0.45, 0.4), heavy: SIMD4<Float> = SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4<Float> = SIMD4(0.9, 0.2, 0.2, 1),
        vertical: SIMD4<Float> = SIMD4(0.2, 0.85, 0.3, 1), width: Float = 1, heavyWidth: Float = 1.4
    ) -> [Self] {
        let rows: [(spacing: Float, pen: Float, across: SIMD4<Float>, up: SIMD4<Float>)] = [(1, width, minor, minor), (count, heavyWidth, heavy, heavy), (0x1p20, heavyWidth, horizontal, vertical)]
        return rows.flatMap { row -> [Self] in
            let ways: [(angle: Float, ink: SIMD4<Float>)] = [(0, row.across), (.pi / 2, row.up)]
            return ways.map { way in Self(.lines.with { family in (family.angle, family.spacing, family.pen) = (way.angle, row.spacing, row.pen) }, ink: way.ink) }
        }
    }
}

extension viewport_marks {
    public static func following(_ axis: SIMD3<Float> = .zero, within radius: Float = 0, spacing: Float) -> Self {
        drawn.with { marks in (marks.paper, marks.axis, marks.neighborhood, marks.unit) = (.surface, packed_float3(axis), radius, spacing) }
    }

    public static let capped = drawn.with { marks in (marks.paper, marks.outline, marks.outline_width) = (.cut, SIMD4(0.1, 0.1, 0.12, 1), 2) }
}

// --- [SURFACES]

extension ViewportSurfaces {
    public func marked(
        _ rows: [viewport_mark], as marks: viewport_marks = .drawn, on plane: ViewportPlane = .ground, sheets additional: [ViewportPlane] = [], toned light: (any MTLTexture)? = nil,
        into ink: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: viewport_marks.refusals(of: Double(rows.count), at: \.count))
        let held = rows.map { row in viewport_mark(row.family.held, ink: row.ink, on: row.material, cut: row.cut, facing: row.facing, sheet: row.sheet) }
        let sheets = ([plane] + cuts + additional).map(\.sheet)
        let (scene, visible) = ((camera.origin.x, camera.origin.y, camera.origin.z), camera.visibleHeight ?? 0)
        var record = marks.held
        (record.camera, record.pixel, record.count) = (try camera.view(of: ink), pixel, UInt32(clamping: held.count))
        return Pass.Plan(reading: reading([viewport_mark_role.tone: light]), writing: writing([viewport_mark_role.picture: ink]), library: Self.library) { [record] request, storage, size, refusal in
            held.withUnsafeBufferPointer { rows in
                sheets.withUnsafeBufferPointer { sheets in
                    let marking = unsafe viewport_marking(
                        marks: record, rows: rows.baseAddress.unsafelyUnwrapped, sheets: sheets.baseAddress, whole: shading_camera_view(), scene: scene, visible: visible,
                        sheet_count: UInt32(sheets.count), reserved: 0)
                    return withUnsafePointer(to: marking) { marking in unsafe viewport_mark_plan(marking, request, storage, size, refusal) }
                }
            }
        }
    }

    public func ghosted(
        _ rows: [viewport_mark], as marks: viewport_marks = .hidden, behind scene: Points, within tolerance: Float = 0.02, into ink: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] { try marked(rows, as: marks, where: .hidden, behind: [scene], within: tolerance, into: ink, graph: &graph) }

    private func marked(
        _ rows: [viewport_mark], as marks: viewport_marks, where reading: viewport_reading, behind scenes: [Points], within tolerance: Float, into ink: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let depths = try Self.plane(.rg32Float, SIMD2(ink.width, ink.height), label: "Viewport.Seen", graph: &graph)
        let measure = viewport_measure.standard.with { measure in (measure.reading, measure.tolerance) = (reading, tolerance) }
        let read = marks.with { marks in marks.weights = packed_float3(x: 1, y: 0, z: 0) }
        return [.plan(try measured(measure, behindNearest: scenes, into: depths)), .plan(try marked(rows, as: read, toned: depths, into: ink))]
    }

    public static func capped(
        _ meshes: [ViewportMesh], cut section: ViewportSection, in rows: [viewport_mark] = viewport_mark.hatch(angle: .radians(.pi / 4)), as marks: viewport_marks = .capped,
        behind scene: Points? = nil, within tolerance: Float = 0.002, from camera: Camera, pixel: Float = 1, into ink: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        func surfaces(showing work: viewport_batch_flags, keepsPositions: Bool = false) throws(RenderingError) -> Self {
            try Self(of: meshes, cut: section, showing: work, from: camera, width: ink.width, height: ink.height, pixel: pixel, keepsPositions: keepsPositions, graph: &graph)
        }
        let caps = try surfaces(showing: [.solids, .curves])
        let left: Points? = try section.isNotched ? surfaces(showing: .faces, keepsPositions: scene.map(\.areDepths) ?? false).points : nil
        let scenes = [scene, left].compactMap(\.self)
        switch scenes.first {
        case nil: return [.plan(try caps.marked(rows, as: marks, into: ink))]
        case .some:
            let full = marks.with { marks in (marks.tone, marks.gamma) = (SIMD2(repeating: -.greatestFiniteMagnitude), 1) }
            return try caps.marked(rows, as: full, where: .seen, behind: scenes, within: tolerance, into: ink, graph: &graph)
        }
    }
}
