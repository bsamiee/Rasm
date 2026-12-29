internal import Algorithms
internal import CoreGraphics
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct RegionSurface: View {
    private struct Drawing: Equatable, Sendable {
        let groups: [RegionGroup]
        let size: CGSize
        let part: CGRect?
    }

    @Environment(\.surfaceEffectContext) private var context
    @Environment(\.layoutDirection) private var direction

    private let groups: [RegionGroup]
    private let effects: ImageEffectChain?
    private let configuration: MetalSurfaceConfiguration
    private let onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)?

    public init(
        _ groups: [RegionGroup], effects: ImageEffectChain? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)? = nil
    ) { (self.groups, self.effects, self.configuration, self.onPresentation) = (groups, effects, configuration, onPresentation) }

    public var body: some View {
        GeometryReader { proxy in
            ForEach(parts(of: proxy.size).indexed(), id: \.index) { _, part in
                let shown = part ?? CGRect(origin: .zero, size: proxy.size)
                surface(over: part, of: proxy.size).environment(\.layoutDirection, direction).frame(width: shown.width, height: shown.height).offset(x: shown.minX, y: shown.minY)
            }
        }.environment(\.layoutDirection, .leftToRight)
    }

    private func parts(of size: CGSize) -> [CGRect?] {
        let (whole, drawn) = (CGRect(origin: .zero, size: size), groups.filter(\.isDrawable))
        let splits = effects == nil && onPresentation == nil && !drawn.isEmpty
        let emptied = { (hole: CGRect, group: RegionGroup) -> CGRect in
            let inset = hole.isNull ? -1 : group.opening(in: context)
            return inset < 0 ? .null : hole.intersection(group.frame.insetBy(dx: inset, dy: inset))
        }
        let hole = splits ? drawn.reduce(whole, emptied).insetBy(dx: 2, dy: 2).integral : .null
        return 2 * hole.width * hole.height > whole.width * whole.height ? whole.strips(around: hole) : [nil]
    }

    private func surface(over part: CGRect?, of size: CGSize) -> some View {
        let drivers = RegionSheet(groups: groups).drivers.union(effects?.drivers ?? [])
        let pipelines = Set(
            groups.lazy.filter(\.isDrawable).map { group in
                let fragment = (group.layer.surface?.backing.opacity ?? 0) > 0 ? "effect_layer_fragment" : "effect_layer_styles_fragment"
                return EffectLibrary.Pipeline.render(vertex: "effect_layer_vertex", fragment: fragment, blend: .premultipliedAlpha)
            })
        let program: MetalSurfaceProgram<Drawing> = .encoder { [effects] graph, drawing throws(RenderingError) in
            let (state, shown, target) = (drawing.state, drawing.frame, drawing.target)
            let sheet = RegionSheet(groups: state.groups).settled(in: shown.context)
            let frame = EffectFrame(bounds: CGRect(origin: .zero, size: state.size), context: shown.context, budget: shown.budget, canvas: state.part)
            switch effects {
            case nil: try sheet.encode(drawing.textures, in: frame, into: &graph)
            case let effects?:
                let page = try drawing.session.resources(of: RegionSheet.self, for: .init(target.width, target.height), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: target.width, height: target.height, pixelFormat: .rgba16Float, label: "Effects.RegionSheet", usage: [.shaderRead, .renderTarget])
                }
                try sheet.encode(EffectTextures(destination: page, session: drawing.session), in: frame, into: &graph)
                try effects.encode(EffectTextures(source: page, destination: target, session: drawing.session), in: frame, into: &graph)
            }
        }
        let reported: (@MainActor @Sendable (SurfacePresentation<Drawing>?) -> Void)? =
            switch onPresentation {
            case nil: nil
            case let report?:
                { @MainActor @Sendable (shown: SurfacePresentation<Drawing>?) in
                    report(shown.map { drawn in SurfacePresentation(state: drawn.state.groups, time: drawn.time, target: drawn.target, presented: drawn.presented, gpu: drawn.gpu) })
                }
            }
        return MetalSurface(
            MetalSurfaceContent(state: Drawing(groups: groups, size: size, part: part), program: program, cadence: drivers.contains(.clock) ? .display : .demand), configuration: configuration,
            pipelines: pipelines, onPresentation: reported)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    fileprivate func strips(around hole: Self) -> [CGRect] {
        [
            Self(x: minX, y: minY, width: width, height: hole.minY - minY), Self(x: minX, y: hole.maxY, width: width, height: maxY - hole.maxY),
            Self(x: minX, y: hole.minY, width: hole.minX - minX, height: hole.height), Self(x: hole.maxX, y: hole.minY, width: maxX - hole.maxX, height: hole.height)
        ].filter { strip in !strip.isEmpty }
    }
}
