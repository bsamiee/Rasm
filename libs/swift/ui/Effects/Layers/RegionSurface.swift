internal import Containers
internal import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RegionSurface: View {
    private struct Drawing: Equatable, Sendable {
        let groups: [RegionGroup]
        let effects: ImageEffectChain?
        let size: CGSize
        let part: CGRect?
    }

    @Init(.ignore) @Environment(\.self) private var environment

    @Init(.public, label: "_") private let groups: [RegionGroup]
    @Init(.public, default: nil) private let effects: ImageEffectChain?
    @Init(.public) private var configuration: MetalSurfaceConfiguration = .init()
    @Init(.public, default: nil) private let onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)?

    public var body: some View {
        let drawn = groups.filter(\.isDrawable)
        let colors = drawn.authoredColors + (effects?.authoredColors ?? [])
        let moves = effects?.drivers.contains(.clock) == true || drawn.contains { group in group.drivers.contains(.clock) }
        let cadence: EffectPass.Cadence = environment.effectTime == nil && moves ? .display : .demand
        GeometryReader { proxy in
            ForEach(parts(of: proxy.size, drawing: drawn, colors: colors), id: \.role) { _, part in
                let shown = part ?? CGRect(origin: .zero, size: proxy.size)
                let state = Drawing(groups: groups, effects: effects, size: proxy.size, part: part)
                let content = MetalSurfaceContent(state: state, program: Self.program, cadence: cadence, invalidation: effects?.isOpaque == true ? .update : .change())
                MetalSurface(content, configuration: configuration, colors: colors, onPresentation: reported).environment(\.layoutDirection, environment.layoutDirection).frame(
                    width: shown.width, height: shown.height
                ).offset(x: shown.minX, y: shown.minY)
            }
        }.environment(\.layoutDirection, .leftToRight)
    }

    private func parts(of size: CGSize, drawing drawn: [RegionGroup], colors: [EffectColor]) -> [(role: Int, part: CGRect?)] {
        switch (effects, onPresentation) {
        case (nil, nil): break
        default: return [(role: 0, part: nil)]
        }
        let whole = CGRect(origin: .zero, size: size)
        let context = EffectContext(resolving: environment, authoredColors: colors)
        let emptied = { (hole: CGRect, group: RegionGroup) -> CGRect in
            let inset = hole.isNull ? -1 : group.opening(in: context)
            return inset < 0 ? .null : hole.intersection(group.frame.insetBy(dx: inset, dy: inset))
        }
        let inset = 2 * context.pixelLength
        let opening = drawn.isEmpty ? .null : drawn.reduce(whole, emptied).insetBy(dx: inset, dy: inset)
        let hole = opening.isEmpty ? .null : opening.inward(to: context.pixelLength)
        return !hole.isEmpty && 2 * hole.width * hole.height > whole.width * whole.height ? whole.strips(around: hole) : [(role: 0, part: nil)]
    }

    private static let program: MetalSurfaceProgram<Drawing> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
        let (state, whole) = (drawing.state, CGRect(origin: .zero, size: drawing.state.size))
        let sheet = RegionSheet(groups: state.groups).settled(in: drawing.frame.context)
        let frame = drawing.frame.with { frame in (frame.bounds, frame.canvas) = (whole, state.part ?? whole) }
        let page =
            try state.effects == nil ? drawing.target : graph.effectTexture(like: drawing.target, format: .rgba16Float, label: "Effects.RegionSheet", usage: [.shaderRead, .shaderWrite, .renderTarget])
        try sheet.encode(EffectTextures(destination: page, session: drawing.session), in: frame, into: &graph)
        try state.effects?.encode(EffectTextures(source: page, destination: drawing.target, session: drawing.session), in: frame, into: &graph)
    }

    private var reported: (@MainActor @Sendable (SurfacePresentation<Drawing>?) -> Void)? {
        onPresentation.map { report in { @MainActor @Sendable (shown: SurfacePresentation<Drawing>?) in report(shown?.map(\.groups)) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    fileprivate func inward(to pixel: CGFloat) -> Self {
        let (left, top) = ((minX / pixel).rounded(.up) * pixel, (minY / pixel).rounded(.up) * pixel)
        return Self(x: left, y: top, width: max(0, (maxX / pixel).rounded(.down) * pixel - left), height: max(0, (maxY / pixel).rounded(.down) * pixel - top))
    }

    fileprivate func strips(around hole: Self) -> [(role: Int, part: CGRect?)] {
        let strips = [
            Self(x: minX, y: minY, width: width, height: hole.minY - minY), Self(x: minX, y: hole.maxY, width: width, height: maxY - hole.maxY),
            Self(x: minX, y: hole.minY, width: hole.minX - minX, height: hole.height), Self(x: hole.maxX, y: hole.minY, width: maxX - hole.maxX, height: hole.height)
        ]
        return strips.enumerated().filter { _, strip in !strip.isEmpty }.map { role, strip in (role: role, part: strip) }
    }
}
