internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct VectorRibbons: Sendable {
    @MemberwiseInit(.package) package struct Stroke: Sendable {
        package var width: Float
        package var style: VectorStrokeStyle = .standard
        package var softness: Float = 0
        package var sketch: vector_sketch? = nil
        package var medium: vector_medium? = nil
    }

    @MemberwiseInit(.package) package struct Joined: Sendable {
        package var paths: Pass.Argument
        package var joints: Pass.Argument
        package var distances: Pass.Argument
    }

    package var strokes: [Stroke]
    package var paints: [SIMD4<Float>] = []
    package var painted: Pass.Argument? = nil
    package var joined: Joined
    package var view: vector_ribbon_view
    package var page: vector_page = vector_page()
    package var heights: (any MTLTexture)? = nil
    package var gathers: Bool = false
    package var colored: Bool = false
    package var blend: PipelineBlendMode = .premultipliedAlpha
}

extension VectorRibbons {
    package func pass(
        _ runs: [(ribbons: Pass.Argument, grid: Pass.MeshGrid)], into target: any MTLTexture, load: MTLLoadAction = .load, label: String, graph: inout PassGraph
    ) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        switch gathers {
        case true:
            let mark = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: target.width, height: target.height, mipmapped: false)
            (mark.usage, mark.storageMode) = (.renderTarget, .memoryless)
            descriptor.colorAttachments[1]?.texture = try graph.texture(mark, label: label)
            descriptor.colorAttachments[1]?.loadAction = .clear
            descriptor.colorAttachments[1]?.storeAction = .dontCare
        case false: ()
        }
        return .render(descriptor: descriptor, label: label) { runs.isEmpty ? [] : commands(runs) }
    }

    private func commands(_ runs: [(ribbons: Pass.Argument, grid: Pass.MeshGrid)]) -> [Pass.RenderCommand] {
        func slot(_ slot: vector_ribbon_slot) -> Pass.Binding { .buffer(Int(slot.rawValue)) }
        func constant(_ constant: vector_ribbon_constant, _ isHeld: Bool) -> (Int, FunctionConstantValue) { (Int(constant.rawValue), .bool(isHeld)) }
        let isSketched = strokes.contains { stroke in stroke.sketch != nil }
        let isInked = strokes.contains { stroke in stroke.medium != nil }
        let firstDashes = strokes.map(\.style.dashes.count).reductions(0, +)
        let firstStations = strokes.map(\.style.stations.count).reductions(0, +)
        let records = zip(strokes, zip(firstDashes, firstStations)).map { stroke, first in stroke.style.record(width: stroke.width, firstDash: first.0, firstStation: first.1).held }
        let (dashes, stations) = (strokes.flatMap(\.style.dashes), strokes.flatMap(\.style.profile).map(\.held))
        let inks =
            painted
            ?? .array(
                paints.map { color in
                    var paint = vector_paint()
                    paint.tint = color
                    return paint
                })
        var bindings: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_paths): joined.paths, slot(vector_ribbon_slot_joints): joined.joints, slot(vector_ribbon_slot_distances): joined.distances,
            slot(vector_ribbon_slot_strokes): .array(records), slot(vector_ribbon_slot_view): .value(view), slot(vector_ribbon_slot_dashes): .array(dashes.isEmpty ? [0] : dashes),
            slot(vector_ribbon_slot_paints): inks, slot(vector_ribbon_slot_stations): .array(stations.isEmpty ? [vector_station()] : stations)
        ]
        bindings[slot(vector_ribbon_slot_softness)] = colored ? .array(strokes.map(\.softness)) : nil
        bindings[slot(vector_ribbon_slot_sketches)] = isSketched ? .array(strokes.map { stroke in (stroke.sketch ?? .once).held }) : nil
        switch isInked {
        case true:
            bindings[slot(vector_ribbon_slot_media)] = .array(strokes.map { stroke in (stroke.medium ?? .even).held })
            bindings[slot(vector_ribbon_slot_page)] = .value(page)
            bindings[.texture(0)] = .texture(heights)
        case false: ()
        }
        let constants = Dictionary(uniqueKeysWithValues: [
            constant(vector_ribbon_constant_colored, colored), constant(vector_ribbon_constant_gathers, gathers), constant(vector_ribbon_constant_inked, isInked),
            constant(vector_ribbon_constant_sketched, isSketched)
        ])
        let shader = Pass.RenderShader.mesh(
            "vector_ribbon_mesh", object: "vector_ribbon_object", fragment: "vector_ribbon_fragment", library: .bundle(VectorScene.shaders), constants: constants,
            blendModes: [gathers ? .disabled : blend])
        let group = MTLSize(width: Int(vector_ribbon_group_pieces), height: 1, depth: 1)
        return runs.map { ribbons, grid in
            var shared = bindings
            shared[slot(vector_ribbon_slot_ribbons)] = ribbons
            return .mesh(shader, grid, meshThreads: group, objectThreads: MTLSize(width: 1, height: 1, depth: 1), sharedBindings: shared)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_sketch {
    public static let once = Self(passes: 1, overshoot: 0, wobble: 0, wavelength: 0, end_pressure: 1, pressing: 1, fading: 0, fading_reach: 0, seed: 0)

    public static let pencil = Self(passes: 2, overshoot: 4, wobble: 0.6, wavelength: 1, end_pressure: 0.6, pressing: 1, fading: 0, fading_reach: 0, seed: 83)
}

extension vector_medium {
    fileprivate static let even = {
        var medium = Self()
        (medium.compliance, medium.response, medium.pigment) = (1_000, 0.01, 1)
        return medium
    }()
}

extension VectorStrokeStyle {
    package func scaled(by factor: Float) -> Self {
        var style = self
        (style.dashes, style.dashPhase, style.dashFade) = (dashes.map { length in length * factor }, dashPhase * factor, dashFade * factor)
        (style.offset, style.start, style.end) = (offset * factor, start.scaled(by: factor), end.scaled(by: factor))
        (style.taper, style.bristles) = (taper * factor, bristles * factor)
        style.stations = stations.map { row in
            var station = row
            station.tip.offset *= factor
            station.tip.taper *= factor
            station.tip.bristles *= factor
            return station
        }
        return style
    }
}

extension VectorStrokeStyle: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { record(width: 1, firstDash: 0, firstStation: 0).refusals + profile.flatMap(\.refusals) } }
