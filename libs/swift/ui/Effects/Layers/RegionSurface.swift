@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import QuartzCore
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct RegionSurface: View {
    private let groups: [RegionGroup]
    private let effects: ImageEffectChain?
    private let configuration: MetalSurfaceConfiguration
    private let onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)?

    public init(
        _ groups: [RegionGroup], effects: ImageEffectChain? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(),
        onPresentation: (@MainActor @Sendable (SurfacePresentation<[RegionGroup]>?) -> Void)? = nil
    ) {
        self.groups = groups
        self.effects = effects
        self.configuration = configuration
        self.onPresentation = onPresentation
    }

    public var body: some View {
        let drivers = RegionSheet(groups: groups).drivers.union(effects?.drivers ?? [])
        let program: MetalSurfaceProgram<[RegionGroup]> = .main(
            .session { [effects] graph, drawable, size, _, groups, context, budget, session throws(RenderingError) in
                let (sheet, frame, target) = (RegionSheet(groups: groups).settled(in: context), EffectFrame(size: size, context: context, budget: budget), drawable.texture)
                switch effects {
                case nil: try sheet.encode(EffectTextures(destination: target, session: session), in: frame, into: &graph)
                case let effects?:
                    let page = try session.resources(of: RegionSheet.self, for: (target.width, target.height), in: graph) { allocator throws(RenderingError) in
                        try allocator.texture(width: target.width, height: target.height, pixelFormat: .rgba16Float, label: "Effects.RegionSheet", usage: [.shaderRead, .renderTarget])
                    }
                    try sheet.encode(EffectTextures(destination: page, session: session), in: frame, into: &graph)
                    try effects.encode(EffectTextures(source: page, destination: target, session: session), in: frame, into: &graph)
                }
            })
        MetalSurface(
            MetalSurfaceContent(state: groups, program: program, cadence: drivers.contains(.clock) ? .display : .demand), configuration: configuration, onPresentation: onPresentation)
    }
}
