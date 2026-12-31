internal import Containers
internal import CoreGraphics
@unsafe @preconcurrency internal import Metal
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct RegionSurface: View {
    private struct Drawing: Equatable, Sendable {
        let groups: [RegionGroup]
        let effects: ImageEffectChain?
        let size: CGSize
        let part: CGRect?

        static func == (left: Self, right: Self) -> Bool { left.groups == right.groups && (left.effects == nil) == (right.effects == nil) && (left.size, left.part) == (right.size, right.part) }
    }

    @Environment(\.self) private var environment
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
            ForEach(parts(of: proxy.size), id: \.role) { _, part in
                let shown = part ?? CGRect(origin: .zero, size: proxy.size)
                surface(over: part, of: proxy.size).environment(\.layoutDirection, direction).frame(width: shown.width, height: shown.height).offset(x: shown.minX, y: shown.minY)
            }
        }.environment(\.layoutDirection, .leftToRight)
    }

    private func parts(of size: CGSize) -> [(role: Int, part: CGRect?)] {
        let (whole, drawn) = (CGRect(origin: .zero, size: size), groups.filter(\.isDrawable))
        let splits = effects == nil && onPresentation == nil && !drawn.isEmpty
        let context = EffectContext(resolving: environment, authoredColors: splits ? RegionSheet(groups: groups).authoredColors : [])
        let emptied = { (hole: CGRect, group: RegionGroup) -> CGRect in
            let inset = hole.isNull ? -1 : group.opening(in: context)
            return inset < 0 ? .null : hole.intersection(group.frame.insetBy(dx: inset, dy: inset))
        }
        let hole = splits ? drawn.reduce(whole, emptied).insetBy(dx: 2, dy: 2).inward(to: context.pixelLength) : .null
        return 2 * hole.width * hole.height > whole.width * whole.height ? whole.strips(around: hole) : [(role: 0, part: nil)]
    }

    private func surface(over part: CGRect?, of size: CGSize) -> some View {
        let sheet = RegionSheet(groups: groups)
        let program: MetalSurfaceProgram<Drawing> = .encoder { graph, drawing throws(RenderingError) in
            let (state, whole) = (drawing.state, CGRect(origin: .zero, size: drawing.state.size))
            let sheet = RegionSheet(groups: state.groups).settled(in: drawing.frame.context)
            let frame = drawing.frame.with { frame in (frame.bounds, frame.canvas) = (whole, state.part ?? whole) }
            let page =
                try state.effects == nil
                ? drawing.target : graph.effectTexture(like: drawing.target, format: .rgba16Float, label: "Effects.RegionSheet", usage: [.shaderRead, .shaderWrite, .renderTarget])
            try sheet.encode(EffectTextures(destination: page, session: drawing.session), in: frame, into: &graph)
            try state.effects?.encode(EffectTextures(source: page, destination: drawing.target, session: drawing.session), in: frame, into: &graph)
        }
        let isMoving = sheet.drivers.union(effects?.drivers ?? []).contains(.clock)
        let content = MetalSurfaceContent(
            state: Drawing(groups: groups, effects: effects, size: size, part: part), program: program, cadence: isMoving ? .display : .demand, invalidation: effects == nil ? .change() : .update)
        let reported = onPresentation.map { report in
            { @MainActor @Sendable (shown: SurfacePresentation<Drawing>?) in
                report(shown.map { drawn in SurfacePresentation(state: drawn.state.groups, frame: drawn.frame, target: drawn.target, presented: drawn.presented, gpu: drawn.gpu) })
            }
        }
        return MetalSurface(content, configuration: configuration, colors: sheet.authoredColors + (effects?.authoredColors ?? []), onPresentation: reported)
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
        return strips.enumerated().filter { _, strip in !strip.isEmpty }.map { role, strip in (role: role + 1, part: strip) }
    }
}
