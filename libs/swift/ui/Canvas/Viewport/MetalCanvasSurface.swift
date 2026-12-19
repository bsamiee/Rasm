public import CoreGraphics
internal import Desktop
public import Effects
public import Foundation
public import Interface
internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalCanvasScheduling: Equatable, Sendable {
    case synchronizedWithOverlays
    case dedicatedRenderThread(stackSize: Int? = nil, cadence: EffectPass.Cadence = .display)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasPresentation<Content: Equatable & Sendable>: Equatable, Sendable {
    public let viewport: CanvasViewport
    public let content: Content
    public let revision: UInt64?

    func damage(from presented: Self?, comparing worldDamage: (Self, Self) -> CGRect?) -> CanvasFrame<Content>.Damage {
        switch presented {
        case let previous? where previous.viewport == viewport:
            let bounds = previous == self ? CGRect.null : worldDamage(previous, self)
            return switch bounds {
            case let region? where region.isNull || (!region.isInfinite && region.origin.isFinite && region.size.isFinite && region.maxX.isFinite && region.maxY.isFinite):
                .region(since: previous, worldBounds: region)
            default: .full
            }
        default: return .full
        }
    }
}

public struct CanvasFrame<Content: Equatable & Sendable>: Sendable {
    public enum Damage: Equatable, Sendable {
        case full
        case region(since: CanvasPresentation<Content>, worldBounds: CGRect)
    }

    public let frame: Frame
    public let presentation: CanvasPresentation<Content>
    public let damage: Damage
    public let context: EffectContext
    public let budget: EffectBudget

    public var viewport: CanvasViewport { presentation.viewport }
    public var content: Content { presentation.content }

    public var worldToDrawable: CGAffineTransform {
        let target = frame.size
        let source = viewport.viewportSize
        let x = source.width > 0 ? CGFloat(target.width) / source.width : viewport.backingScale
        let y = source.height > 0 ? CGFloat(target.height) / source.height : viewport.backingScale
        return viewport.worldToViewport.concatenating(.init(scaleX: x, y: y))
    }

    public var contentDamagePixels: CGRect {
        let size = frame.size
        let drawable = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        switch damage {
        case .full: return drawable
        case .region(_, let region) where region.isNull: return .null
        case .region(_, let region):
            let projected = region.applying(worldToDrawable)
            return projected.origin.isFinite && projected.size.isFinite && projected.maxX.isFinite && projected.maxY.isFinite ? projected.integral.intersection(drawable) : drawable
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalCanvasSurface<Content: Equatable & Sendable, Overlay: View>: View {
    @Binding private var viewport: CanvasViewport
    @State private var presented: CanvasPresentation<Content>?
    @State private var surfaceStatus: MetalSurfaceStatus = .idle
    private let content: Content
    private let revision: UInt64?
    private let mode: MetalCanvasScheduling
    private let configuration: MetalSurfaceConfiguration
    private let bundle: Bundle?
    private let contentBounds: CGRect?
    private let fit: CanvasFit
    private let rubberBand: RubberBand?
    private let isNavigationEnabled: Bool
    private let navigation: CanvasNavigation
    private let wheelPolicy: CanvasWheelPolicy?
    private let shortcuts: CanvasZoomShortcuts
    private let authoredColors: Set<Color>
    private let pipelines: Set<EffectLibrary.Pipeline>
    private let worldDamage: @Sendable (CanvasPresentation<Content>, CanvasPresentation<Content>) -> CGRect?
    private let onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)?
    private let onNavigation: (() -> Void)?
    private let passes: @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass]
    private let overlay: (CanvasPresentation<Content>) -> Overlay

    public init(
        viewport: Binding<CanvasViewport>, content: Content, revision: UInt64? = nil, mode: MetalCanvasScheduling = .synchronizedWithOverlays, configuration: MetalSurfaceConfiguration? = nil,
        bundle: Bundle? = nil, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .all,
        wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), authoredColors: Set<Color> = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        worldDamage: @escaping @Sendable (_ previous: CanvasPresentation<Content>, _ current: CanvasPresentation<Content>) -> CGRect? = { _, _ in nil }, onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass],
        @ContentBuilder overlay: @escaping (CanvasPresentation<Content>) -> Overlay
    ) {
        _viewport = viewport
        self.content = content
        self.revision = revision
        self.mode = mode
        let baseConfiguration = configuration ?? MetalSurfaceConfiguration(presentsWithTransaction: mode == .synchronizedWithOverlays)
        self.configuration = baseConfiguration.with { settings in
            settings.contentsGravity = .topLeft
            settings.emptyFrame = .clear
            switch mode {
            case .dedicatedRenderThread(let stackSize?, _): settings.executionPolicy = .dedicatedThread(stackSize: stackSize)
            case .synchronizedWithOverlays, .dedicatedRenderThread(nil, _): ()
            }
        }
        self.bundle = bundle
        self.contentBounds = contentBounds
        self.fit = fit
        self.rubberBand = rubberBand
        self.isNavigationEnabled = isNavigationEnabled
        self.navigation = navigation
        self.wheelPolicy = wheelPolicy
        self.shortcuts = shortcuts
        self.authoredColors = authoredColors
        self.pipelines = pipelines
        self.worldDamage = worldDamage
        self.onNavigation = onNavigation
        self.onSelection = onSelection
        self.passes = passes
        self.overlay = overlay
    }

    public init(
        viewport: Binding<CanvasViewport>, content: Content, revision: UInt64? = nil, mode: MetalCanvasScheduling = .synchronizedWithOverlays, configuration: MetalSurfaceConfiguration? = nil,
        bundle: Bundle? = nil, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .all,
        wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), authoredColors: Set<Color> = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        worldDamage: @escaping @Sendable (_ previous: CanvasPresentation<Content>, _ current: CanvasPresentation<Content>) -> CGRect? = { _, _ in nil }, onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass]
    ) where Overlay == EmptyView {
        self.init(
            viewport: viewport, content: content, revision: revision, mode: mode, configuration: configuration, bundle: bundle, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand,
            isNavigationEnabled: isNavigationEnabled, navigation: navigation, wheelPolicy: wheelPolicy, shortcuts: shortcuts, authoredColors: authoredColors, pipelines: pipelines,
            worldDamage: worldDamage, onNavigation: onNavigation, onSelection: onSelection, passes: passes, overlay: { _ in EmptyView() })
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

    private var usesPresentedLock: Bool {
        switch (surfaceStatus, presented) {
        case (.active, .some): true
        default: false
        }
    }

    public var body: some View {
        let displayed = usesPresentedLock ? presented : nil
        let effectivePresentation: CanvasViewportPresentation =
            switch displayed {
            case let snapshot?: .presented(snapshot.viewport)
            case nil: .live
            }
        let build = Self.makePassBuilder(passes: passes, worldDamage: worldDamage, displayed: displayed)
        InfiniteCanvas(
            viewport: $viewport, presentation: effectivePresentation, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation,
            wheelPolicy: wheelPolicy, shortcuts: shortcuts, onNavigation: onNavigation,
            onSelection: onSelection.map { select in { point in select(point, displayed ?? CanvasPresentation(viewport: viewport, content: content, revision: revision)) } },
            background: { current in
                let requested = CanvasPresentation(viewport: current, content: content, revision: revision)
                let scheduling: MetalSurfaceScheduling<CanvasPresentation<Content>> =
                    switch mode {
                    case .synchronizedWithOverlays: .onDemandPasses(state: requested, bundle: bundle, revision: requested.revision, passes: build)
                    case .dedicatedRenderThread(let stackSize, let cadence):
                        .dedicatedPasses(
                            stackSize: stackSize ?? MetalSurfaceExecutionPolicy.defaultStackSize, state: requested, bundle: bundle, cadence: cadence, revision: requested.revision, passes: build)
                    }
                MetalSurface(
                    scheduling: scheduling, configuration: configuration, authoredColors: authoredColors, pipelines: pipelines,
                    onPresentation: { presentation in withTransaction(\.disablesAnimations, true) { presented = presentation } }, onStatusChange: { next in surfaceStatus = next }
                ).allowsHitTesting(false)
            }, content: { activeViewport in overlay(displayed ?? CanvasPresentation(viewport: activeViewport, content: content, revision: revision)) })
    }

    private static func makePassBuilder(
        passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass], worldDamage: @escaping @Sendable (CanvasPresentation<Content>, CanvasPresentation<Content>) -> CGRect?,
        displayed: CanvasPresentation<Content>?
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
                try passes(CanvasFrame(frame: frame, presentation: requested, damage: requested.damage(from: displayed, comparing: worldDamage), context: context, budget: budget))
            default: throw RenderingError(.cancelled)
            }
        }
    }
}
