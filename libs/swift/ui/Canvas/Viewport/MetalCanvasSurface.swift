public import CoreGraphics
internal import Desktop
public import Effects
public import Foundation
internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalCanvasScheduling: Equatable, Sendable {
    case synchronizedWithOverlays
    case dedicatedRenderThread(stackSize: Int? = nil)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasPresentation<Content: Equatable & Sendable>: Equatable, Sendable {
    public let viewport: CanvasViewport
    public let content: Content
    public let revision: UInt64?

    func damage(from presented: Self?, comparing worldDamage: (Content, Content) -> CGRect?) -> CanvasFrame<Content>.Damage {
        switch presented {
        case let previous? where previous.viewport == viewport && previous.revision == revision:
            let bounds = previous.content == content ? CGRect.null : worldDamage(previous.content, content)
            return switch bounds {
            case let region? where region.isNull || (!region.isInfinite && region.origin.isFinite && region.size.isFinite && region.maxX.isFinite && region.maxY.isFinite):
                .region(since: previous.content, worldBounds: region)
            default: .full
            }
        default: return .full
        }
    }
}

public struct CanvasFrame<Content: Equatable & Sendable>: Sendable {
    public enum Damage: Equatable, Sendable {
        case full
        case region(since: Content, worldBounds: CGRect)
    }

    public let frame: Frame
    public let viewport: CanvasViewport
    public let content: Content
    public let damage: Damage
    public let context: EffectContext
    public let budget: EffectBudget
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalCanvasSurface<Content: Equatable & Sendable, Overlay: View>: View {
    @Binding private var viewport: CanvasViewport
    @State private var presented: CanvasPresentation<Content>?
    private let content: Content
    private let revision: UInt64?
    private let mode: MetalCanvasScheduling
    private let configuration: MetalSurfaceConfiguration
    private let bundle: Bundle?
    private let contentBounds: CGRect?
    private let isNavigationEnabled: Bool
    private let worldDamage: @Sendable (Content, Content) -> CGRect?
    private let onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)?
    private let passes: @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass]
    private let overlay: (CanvasPresentation<Content>) -> Overlay

    /// Supply a revision for captured resources outside `content`. Change it when they require a full frame.
    public init(
        viewport: Binding<CanvasViewport>, content: Content, revision: UInt64? = nil, mode: MetalCanvasScheduling = .synchronizedWithOverlays, configuration: MetalSurfaceConfiguration? = nil,
        bundle: Bundle? = nil, contentBounds: CGRect? = nil, isNavigationEnabled: Bool = true, worldDamage: @escaping @Sendable (_ previous: Content, _ current: Content) -> CGRect? = { _, _ in nil },
        onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass],
        @ContentBuilder overlay: @escaping (CanvasPresentation<Content>) -> Overlay
    ) {
        _viewport = viewport
        self.content = content
        self.revision = revision
        self.mode = mode
        self.configuration = (configuration ?? MetalSurfaceConfiguration(presentsWithTransaction: mode == .synchronizedWithOverlays)).with { settings in
            settings.contentsGravity = .topLeft
            settings.emptyFrame = .clear
        }
        self.bundle = bundle
        self.contentBounds = contentBounds
        self.isNavigationEnabled = isNavigationEnabled
        self.worldDamage = worldDamage
        self.onSelection = onSelection
        self.passes = passes
        self.overlay = overlay
    }

    public init(
        viewport: Binding<CanvasViewport>, content: Content, revision: UInt64? = nil, mode: MetalCanvasScheduling = .synchronizedWithOverlays, configuration: MetalSurfaceConfiguration? = nil,
        bundle: Bundle? = nil, contentBounds: CGRect? = nil, isNavigationEnabled: Bool = true, worldDamage: @escaping @Sendable (_ previous: Content, _ current: Content) -> CGRect? = { _, _ in nil },
        onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass]
    ) where Overlay == EmptyView {
        self.init(
            viewport: viewport, content: content, revision: revision, mode: mode, configuration: configuration, bundle: bundle, contentBounds: contentBounds, isNavigationEnabled: isNavigationEnabled,
            worldDamage: worldDamage, onSelection: onSelection, passes: passes, overlay: { _ in EmptyView() })
    }

    public init(
        viewport: Binding<CanvasViewport>, revision: UInt64? = nil, mode: MetalCanvasScheduling = .synchronizedWithOverlays, configuration: MetalSurfaceConfiguration? = nil, bundle: Bundle? = nil,
        contentBounds: CGRect? = nil, isNavigationEnabled: Bool = true, onSelection: ((CGPoint, CanvasPresentation<EmptySurfaceState>) -> Void)? = nil,
        @PassBuilder passes: @escaping @Sendable (CanvasFrame<EmptySurfaceState>) throws(RenderingError) -> [Pass],
        @ContentBuilder overlay: @escaping (CanvasPresentation<EmptySurfaceState>) -> Overlay = { _ in EmptyView() }
    ) where Content == EmptySurfaceState {
        self.init(
            viewport: viewport, content: EmptySurfaceState(), revision: revision, mode: mode, configuration: configuration, bundle: bundle, contentBounds: contentBounds,
            isNavigationEnabled: isNavigationEnabled, onSelection: onSelection, passes: passes, overlay: overlay)
    }

    public var body: some View {
        let displayed = presented
        let build = Self.makePassBuilder(passes: passes, worldDamage: worldDamage, displayed: displayed)
        InfiniteCanvas(
            viewport: $viewport, presentation: .presented(displayed?.viewport), contentBounds: contentBounds, isNavigationEnabled: isNavigationEnabled,
            onSelection: displayed.flatMap { snapshot in onSelection.map { select in { select($0, snapshot) } } },
            background: { current in
                let requested = CanvasPresentation(viewport: current, content: content, revision: revision)
                let scheduling: MetalSurfaceScheduling<CanvasPresentation<Content>> =
                    switch mode {
                    case .synchronizedWithOverlays: .onDemandPasses(state: requested, bundle: bundle, revision: requested.revision, passes: build)
                    case .dedicatedRenderThread(let stackSize): .dedicatedPasses(stackSize: stackSize ?? MetalSurfaceRenderThread.defaultStackSize, state: requested, bundle: bundle, passes: build)
                    }
                MetalSurface(scheduling: scheduling, configuration: configuration) { presentation in withTransaction(\.disablesAnimations, true) { presented = presentation } }.allowsHitTesting(false)
            }, content: { _ in displayed.map(overlay) })
    }

    private static func makePassBuilder(
        passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass], worldDamage: @escaping @Sendable (Content, Content) -> CGRect?, displayed: CanvasPresentation<Content>?
    ) -> @Sendable (Frame, CanvasPresentation<Content>, EffectContext, EffectBudget) throws(RenderingError) -> [Pass] {
        { frame, requested, context, budget in
            let viewport = requested.viewport
            let size = viewport.viewportSize
            let scale = viewport.backingScale
            let extent = frame.size
            let drawableSize = CGSize(width: extent.width, height: extent.height)
            let expected = CGSize(width: (size.width * scale).rounded(.up), height: (size.height * scale).rounded(.up))
            return switch drawableSize {
            case expected where expected.isPositiveFinite:
                try passes(
                    CanvasFrame(frame: frame, viewport: viewport, content: requested.content, damage: requested.damage(from: displayed, comparing: worldDamage), context: context, budget: budget))
            default: throw RenderingError(.cancelled)
            }
        }
    }
}
