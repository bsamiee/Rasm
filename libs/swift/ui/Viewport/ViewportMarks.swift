internal import Containers
internal import Effects
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import ViewportLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_mark {
    public static let defaultInk = SIMD4<Float>(0.1, 0.1, 0.12, 1)

    public init(
        _ family: shading_hatch_family, ink: SIMD4<Float>, on material: UInt32 = viewport_every_surface, cut plane: UInt32 = viewport_every_surface, facing: viewport_facing = .any, sheet: UInt32 = 0
    ) { self.init(family: family, ink: ink, material: material, cut: plane, facing: facing, sheet: sheet) }

    public static func hatch(
        angle: Float = 0.5, wander: Float = 0.2, width: Float = 0.86, crossingFrom onset: Float = 0.2, over softness: Float = 0.2, ink: SIMD4<Float> = viewport_mark.defaultInk
    ) -> [Self] {
        let first = shading_hatch_family.lines.with { family in (family.angle, family.wander, family.marks.width) = (angle, wander, width) }
        let second = first.with { family in (family.angle, family.marks.onset, family.marks.full) = (angle + .pi / 2, onset, onset + softness) }
        return [Self(first, ink: ink), Self(second, ink: ink)]
    }

    public static func dots(angle: Float = 0.5, diameter: Float = 1, ink: SIMD4<Float> = viewport_mark.defaultInk) -> [Self] {
        [Self(.dots.with { family in (family.angle, family.marks.width) = (angle, diameter) }, ink: ink)]
    }

    public static func grid(
        heavyEvery count: Float = 10, minor: SIMD4<Float> = SIMD4(0.4, 0.4, 0.45, 0.4), heavy: SIMD4<Float> = SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4<Float> = SIMD4(0.9, 0.2, 0.2, 1),
        vertical: SIMD4<Float> = SIMD4(0.2, 0.85, 0.3, 1), width: Float = 1, heavyWidth: Float = 1.4, spacing: Float = 1, axisSpacing: Float = 0x1p20
    ) -> [Self] {
        let rows: [(spacing: Float, pen: Float, across: SIMD4<Float>, up: SIMD4<Float>)] = [
            (spacing, width, minor, minor), (count * spacing, heavyWidth, heavy, heavy), (axisSpacing, heavyWidth, horizontal, vertical)
        ]
        return rows.flatMap { row -> [Self] in
            let ways: [(angle: Float, ink: SIMD4<Float>)] = [(0, row.across), (.pi / 2, row.up)]
            return ways.map { way in Self(.lines.with { family in (family.angle, family.spacing, family.pen) = (way.angle, row.spacing, row.pen) }, ink: way.ink) }
        }
    }
}

extension viewport_marks {
    public static func capped(outline: SIMD4<Float> = viewport_mark.defaultInk, width: Float = 2) -> Self {
        drawn.with { marks in (marks.paper, marks.outline, marks.outline_width) = (.cut, outline, width) }
    }

    public static func following(_ axis: SIMD3<Float> = .zero, within radius: Float = 0, spacing: Float) -> Self {
        drawn.with { marks in (marks.paper, marks.axis, marks.neighborhood, marks.unit) = (.surface, packed_float3(axis), radius, spacing) }
    }
}

extension ViewportSurfaces {
    public func marked(
        _ rows: [viewport_mark], as marks: viewport_marks = .drawn, on plane: ViewportPlane = .ground, sheets additional: [ViewportPlane] = [], toned light: (any MTLTexture)? = nil,
        into ink: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: viewport_marks.refusals(of: Double(rows.count), at: \.count))
        try RenderingError.require(cuts.count <= Int(viewport_section_most_planes), .capacity(cuts.count, limit: Int(viewport_section_most_planes)))
        let limit = Int(viewport_section_most_planes + viewport_most_marks)
        try RenderingError.require(additional.count <= limit - cuts.count, .capacity(additional.count, limit: limit - cuts.count))
        try RenderingError.require(marks.paper != .cut || !cuts.isEmpty, .requiredInput)
        try RenderingError.require(rows.allSatisfy { row in row.cut == viewport_every_surface || row.cut <= cuts.count }, .region)
        try RenderingError.require(rows.allSatisfy { row in row.family.spacing.isNormal && row.family.spacing > 0 }, .parameters)
        let held = rows.map { row in row.with { row in row.family = row.family.held } }
        let sheets = ([plane] + cuts + additional).map(\.sheet)
        let (views, origin) = (try views, camera.origin)
        let record = marks.held.with { record in (record.camera, record.pixel, record.count) = (views.local, camera.pixel, UInt32(held.count)) }
        return unsafe Pass.Plan(viewport_mark_plan, reading: reading([viewport_mark_role.tone: light]), writing: writing([viewport_mark_role.picture: ink]), library: EffectLibrary.planLibrary) {
            [visible = camera.camera.visibleHeight ?? 0] arena in
            unsafe viewport_marking(
                marks: record, rows: arena.copy(held), sheets: arena.copy(sheets), whole: views.whole, scene: (origin.x, origin.y, origin.z), visible: visible, sheet_count: UInt32(sheets.count),
                reserved: 0)
        }
    }

    public func ghosted(_ rows: [viewport_mark], as marks: viewport_marks = .hidden, behind scene: Points, within tolerance: Float = 0.02, into ink: any MTLTexture) -> [Pass] {
        [marked(rows, as: marks, where: .hidden, hiding: scene.bound(.scene, .scene_depths), within: tolerance, into: ink)]
    }

    public static func capped(
        _ meshes: [ViewportMesh], shown: [UInt32]? = nil, cut section: ViewportSection, in rows: [viewport_mark] = viewport_mark.hatch(angle: .pi / 4), as marks: viewport_marks = .capped(),
        behind scene: Points? = nil, within tolerance: Float = 0.002, from camera: ViewportCamera, into ink: any MTLTexture
    ) -> Pass {
        .recorded("Viewport.Caps", filling: ink) { graph throws(RenderingError) in
            try RenderingError.require(!section.planes.isEmpty, .requiredInput)
            try scene?.requireGrid(over: ink)
            let model = try Model(meshes, shown: shown, cut: section, showing: .all, from: camera, on: ink.device)
            let bodies = try model.stored(in: &graph)
            func surfaces(showing work: viewport_batch_flags, keeping roles: Set<viewport_surface_role>) throws(RenderingError) -> Self {
                try model.raster(bodies, cut: section, showing: work, from: camera, size: ink.extent, keeping: roles, graph: &graph)
            }
            let depth = try camera.views(over: ink.extent).local.depth
            let isSigned = depth.reciprocal == 0 && min(depth.offset, depth.offset + depth.scale) <= 0
            let before = scene?.bound(viewport_measure_role.scene, .scene_depths) ?? [:]
            let left: viewport_surface_role = before[.scene_depths] != nil || before.isEmpty && isSigned ? .positions : .depths
            let caps = try surfaces(showing: [.solids, .curves], keeping: [isSigned ? .positions : .depths, .normals, .identities])
            let faces = try section.isNotched ? surfaces(showing: .faces, keeping: [left]).points.bound(viewport_measure_role.scene, .scene_depths) : [:]
            let hiding = Dictionary(uniqueKeysWithValues: Array(before) + Array(faces))
            let full = marks.with { marks in (marks.tone, marks.gamma) = (SIMD2(repeating: -.greatestFiniteMagnitude), 1) }
            try graph.encode(hiding.isEmpty ? .plan(caps.marked(rows, as: marks, into: ink)) : caps.marked(rows, as: full, where: .seen, hiding: hiding, within: tolerance, into: ink))
        }
    }

    private func marked(
        _ rows: [viewport_mark], as marks: viewport_marks, where reading: viewport_reading, hiding scenes: [viewport_measure_role: any MTLTexture], within tolerance: Float, into ink: any MTLTexture
    ) -> Pass {
        let measure = viewport_measure.standard.with { measure in (measure.reading, measure.tolerance) = (reading, tolerance) }
        let read = marks.with { marks in marks.weights = packed_float3(x: 1, y: 0, z: 0) }
        return .transient(.plane(.rg32Float, over: ink.extent), label: "Viewport.Seen") { depths throws(RenderingError) in
            Pass.plan(try measured(Reading(measure), hiding: scenes, into: depths))
            Pass.plan(try marked(rows, as: read, toned: depths, into: ink))
        }
    }
}
