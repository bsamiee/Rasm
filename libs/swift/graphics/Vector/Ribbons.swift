internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency package import Metal
package import Rendering
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct VectorRibbons: Sendable {
    @MemberwiseInit(.package) package struct Stroke: Sendable {
        package var width: Float
        package var style: VectorStrokeStyle = .standard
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_sketch {
    public static let once = Self(passes: 1, overshoot: 0, wobble: 0, wavelength: 0, end_pressure: 1, pressing: 1, fading: 0, fading_reach: 0, seed: 0)

    public static let pencil = Self(passes: 2, overshoot: 4, wobble: 0.6, wavelength: 1, end_pressure: 0.6, pressing: 1, fading: 0, fading_reach: 0, seed: 83)
}

extension vector_sketch: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension vector_medium {
    fileprivate static let even = {
        var medium = Self()
        (medium.compliance, medium.response, medium.pigment) = (1_000, 0.01, 1)
        return medium
    }()
}

extension vector_medium: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension vector_page: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension VectorStrokeStyle {
    package func scaled(by factor: Float) -> Self {
        var style = self
        (style.dashes, style.dashPhase, style.dashFade) = (dashes.map { length in length * factor }, dashPhase * factor, dashFade * factor)
        (style.offset, style.startTaper, style.endTaper) = (offset * factor, startTaper * factor, endTaper * factor)
        (style.bristleWidth, style.bristleLength, style.arrow) = (bristleWidth * factor, bristleLength * factor, arrow * factor)
        return style
    }
}

extension VectorRibbons {
    package func pass(
        _ runs: [(ribbons: Pass.Argument, grid: Pass.MeshGrid)], into target: any MTLTexture, load: MTLLoadAction = .load, naming names: (any MTLTexture)? = nil, label: String, graph: inout PassGraph
    ) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        let mark = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: target.width, height: target.height, mipmapped: false)
        (mark.usage, mark.storageMode) = (.renderTarget, .memoryless)
        let gathers = gathers && names == nil
        descriptor.colorAttachments[1]?.texture = try gathers ? graph.texture(mark, label: label) : nil
        (descriptor.colorAttachments[1]?.loadAction, descriptor.colorAttachments[1]?.storeAction) = (gathers ? .clear : .dontCare, .dontCare)
        descriptor.colorAttachments[2]?.texture = names
        (descriptor.colorAttachments[2]?.loadAction, descriptor.colorAttachments[2]?.storeAction) = names == nil ? (.dontCare, .dontCare) : (.load, .store)
        return .render(descriptor: descriptor, label: label) { runs.map { ribbons, grid in command(ribbons, grid, gathers: gathers, isIdentified: names != nil) } }
    }

    private func command(_ ribbons: Pass.Argument, _ grid: Pass.MeshGrid, gathers: Bool, isIdentified: Bool) -> Pass.RenderCommand {
        func slot(_ slot: vector_ribbon_slot) -> Pass.Binding { .buffer(Int(slot.rawValue)) }
        func constant(_ constant: vector_ribbon_constant, _ isHeld: Bool) -> (Int, FunctionConstantValue) { (Int(constant.rawValue), .bool(isHeld)) }
        let isSketched = strokes.contains { stroke in stroke.sketch != nil }
        let isInked = strokes.contains { stroke in stroke.medium != nil }
        let firsts = zip(strokes.map(\.style.dashes.count).reductions(0, +), strokes.map(\.style.widths.count).reductions(0, +))
        let records = zip(strokes, firsts).map { stroke, first in stroke.style.record(width: stroke.width, firstDash: first.0, firstWidth: first.1) }
        let (dashes, widths) = (strokes.flatMap(\.style.dashes), strokes.flatMap(\.style.profile))
        let paints = paints.map { color in
            var paint = vector_paint()
            paint.tint = color
            return paint
        }
        let sketches: [Pass.Binding: Pass.Argument] = isSketched ? [slot(vector_ribbon_slot_sketches): .array(strokes.map { stroke in stroke.sketch ?? .once })] : [:]
        let laid: [Pass.Binding: Pass.Argument] =
            isInked
            ? [slot(vector_ribbon_slot_media): .array(strokes.map { stroke in stroke.medium ?? .even }), slot(vector_ribbon_slot_page): .value(page), .texture(0): .texture(heights)] : [:]
        let painted: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_dashes): .array(dashes.isEmpty ? [0] : dashes), slot(vector_ribbon_slot_paints): painted ?? .array(paints),
            slot(vector_ribbon_slot_widths): .array(widths.isEmpty ? [vector_width()] : widths)
        ]
        let shared: [Pass.Binding: Pass.Argument] = [slot(vector_ribbon_slot_ribbons): ribbons, slot(vector_ribbon_slot_strokes): .array(records), slot(vector_ribbon_slot_view): .value(view)]
        let constants = FunctionConstants(
            Dictionary(uniqueKeysWithValues: [
                constant(vector_ribbon_constant_gathers, gathers), constant(vector_ribbon_constant_identified, isIdentified), constant(vector_ribbon_constant_inked, isInked),
                constant(vector_ribbon_constant_sketched, isSketched)
            ]))
        return .mesh(
            .mesh(
                "vector_ribbon_mesh", object: "vector_ribbon_object", fragment: "vector_ribbon_fragment", library: .bundle(VectorScene.shaders), constants: constants,
                blendModes: [gathers ? .disabled : .premultipliedAlpha, .disabled, .disabled]), grid, meshThreads: MTLSize(width: Int(vector_ribbon_group_pieces), height: 1, depth: 1),
            objectThreads: MTLSize(width: 1, height: 1, depth: 1),
            meshBindings: [slot(vector_ribbon_slot_paths): joined.paths, slot(vector_ribbon_slot_joints): joined.joints, slot(vector_ribbon_slot_distances): joined.distances],
            fragmentBindings: painted.merging(laid) { _, laid in laid }, sharedBindings: shared.merging(sketches) { _, own in own })
    }
}
