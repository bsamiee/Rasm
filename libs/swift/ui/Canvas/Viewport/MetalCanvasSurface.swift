public import CoreGraphics
internal import Desktop
public import Effects
internal import Foundation
public import Interface
internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalCanvasScheduling: Equatable, Sendable {
    case synchronizedWithOverlays
    case main(cadence: EffectPass.Cadence = .demand)
    case background(cadence: EffectPass.Cadence = .display, on: MetalSurfaceExecutionPolicy = .sharedRunLoop())

    fileprivate var cadence: EffectPass.Cadence {
        switch self {
        case .synchronizedWithOverlays: .demand
        case .main(let cadence), .background(let cadence, _): cadence
        }
    }

    fileprivate func program<State: Equatable & Sendable>(
        bundle: ShaderBundle?, passes: @escaping @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass]
    ) -> MetalSurfaceProgram<State> {
        switch self {
        case .synchronizedWithOverlays, .main: .main(.passes(bundle: bundle, passes))
        case .background(_, let execution): .background(.passes(bundle: bundle, passes), on: execution)
        }
    }
}

public struct CanvasPresentation<Content: Equatable & Sendable>: Equatable, Sendable {
    public let viewport: CanvasViewport
    public let content: Content
    public let invalidation: MetalSurfaceInvalidation

    func damage(from presented: Self?, comparing worldDamage: (Self, Self) -> CGRect?) -> CanvasFrame<Content>.Damage {
        switch (presented, invalidation) {
        case (let previous?, .change) where previous.viewport == viewport:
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

public struct MetalCanvasSurface<Content: Equatable & Sendable, Overlay: View>: View {
    @Binding private var viewport: CanvasViewport
    @State private var presented: CanvasPresentation<Content>?
    @State private var isSurfaceActive = false
    private let content: Content
    private let invalidation: MetalSurfaceInvalidation
    private let mode: MetalCanvasScheduling
    private let configuration: MetalSurfaceConfiguration
    private let bundle: ShaderBundle?
    private let contentBounds: CGRect?
    private let limits: CanvasLimits
    private let fit: CanvasFit
    private let rubberBand: RubberBand?
    private let isNavigationEnabled: Bool
    private let navigation: CanvasNavigation
    private let wheelPolicy: CanvasWheelPolicy?
    private let shortcuts: CanvasZoomShortcuts
    private let grid: CanvasGridPolicy?
    private let snapping: CanvasSnapping
    private let authoredColors: Set<Color>
    private let pipelines: Set<EffectLibrary.Pipeline>
    private let worldDamage: @Sendable (CanvasPresentation<Content>, CanvasPresentation<Content>) -> CGRect?
    private let onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)?
    private let onNavigation: (() -> Void)?
    private let passes: @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass]
    private let overlay: (CanvasPresentation<Content>) -> Overlay

    public init(
        viewport: Binding<CanvasViewport>, content: Content, invalidation: MetalSurfaceInvalidation = .change(), mode: MetalCanvasScheduling = .synchronizedWithOverlays,
        configuration: MetalSurfaceConfiguration = .init(), bundle: ShaderBundle? = nil, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(),
        rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(),
        grid: CanvasGridPolicy? = nil, snapping: CanvasSnapping = .free, authoredColors: Set<Color> = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        worldDamage: @escaping @Sendable (_ previous: CanvasPresentation<Content>, _ current: CanvasPresentation<Content>) -> CGRect? = { _, _ in nil }, onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass],
        @ContentBuilder overlay: @escaping (CanvasPresentation<Content>) -> Overlay
    ) {
        _viewport = viewport
        self.content = content
        self.invalidation = invalidation
        self.mode = mode
        self.configuration = configuration.with { settings in
            settings.contentsGravity = .topLeft
            settings.emptyFrame = .clear
            settings.presentsWithTransaction = mode == .synchronizedWithOverlays || settings.presentsWithTransaction
        }
        self.bundle = bundle
        self.contentBounds = contentBounds
        self.limits = limits
        self.fit = fit
        self.rubberBand = rubberBand
        self.isNavigationEnabled = isNavigationEnabled
        self.navigation = navigation
        self.wheelPolicy = wheelPolicy
        self.shortcuts = shortcuts
        self.grid = grid
        self.snapping = snapping
        self.authoredColors = authoredColors
        self.pipelines = pipelines
        self.worldDamage = worldDamage
        self.onNavigation = onNavigation
        self.onSelection = onSelection
        self.passes = passes
        self.overlay = overlay
    }

    public init(
        viewport: Binding<CanvasViewport>, content: Content, invalidation: MetalSurfaceInvalidation = .change(), mode: MetalCanvasScheduling = .synchronizedWithOverlays,
        configuration: MetalSurfaceConfiguration = .init(), bundle: ShaderBundle? = nil, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(),
        rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(),
        grid: CanvasGridPolicy? = nil, snapping: CanvasSnapping = .free, authoredColors: Set<Color> = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        worldDamage: @escaping @Sendable (_ previous: CanvasPresentation<Content>, _ current: CanvasPresentation<Content>) -> CGRect? = { _, _ in nil }, onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint, CanvasPresentation<Content>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<Content>) throws(RenderingError) -> [Pass]
    ) where Overlay == EmptyView {
        self.init(
            viewport: viewport, content: content, invalidation: invalidation, mode: mode, configuration: configuration, bundle: bundle, contentBounds: contentBounds, limits: limits, fit: fit,
            rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation, wheelPolicy: wheelPolicy, shortcuts: shortcuts, grid: grid, snapping: snapping,
            authoredColors: authoredColors, pipelines: pipelines, worldDamage: worldDamage, onNavigation: onNavigation, onSelection: onSelection, passes: passes, overlay: { _ in EmptyView() })
    }

    public init(
        viewport: Binding<CanvasViewport>, invalidation: MetalSurfaceInvalidation = .update, mode: MetalCanvasScheduling = .synchronizedWithOverlays,
        configuration: MetalSurfaceConfiguration = .init(), bundle: ShaderBundle? = nil, contentBounds: CGRect? = nil, isNavigationEnabled: Bool = true,
        onSelection: ((CGPoint, CanvasPresentation<EmptySurfaceState>) -> Void)? = nil, @PassBuilder passes: @escaping @Sendable (CanvasFrame<EmptySurfaceState>) throws(RenderingError) -> [Pass],
        @ContentBuilder overlay: @escaping (CanvasPresentation<EmptySurfaceState>) -> Overlay = { _ in EmptyView() }
    ) where Content == EmptySurfaceState {
        self.init(
            viewport: viewport, content: EmptySurfaceState(), invalidation: invalidation, mode: mode, configuration: configuration, bundle: bundle, contentBounds: contentBounds,
            isNavigationEnabled: isNavigationEnabled, onSelection: onSelection, passes: passes, overlay: overlay)
    }

    public var body: some View {
        let displayed = isSurfaceActive ? presented : nil
        let effectivePresentation: CanvasViewportPresentation =
            switch displayed {
            case let snapshot?: .presented(snapshot.viewport)
            case nil: .live
            }
        let program = mode.program(bundle: bundle, passes: Self.makePassBuilder(passes: passes, worldDamage: worldDamage, displayed: displayed))
        InfiniteCanvas(
            viewport: $viewport, presentation: effectivePresentation, contentBounds: contentBounds, limits: limits, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled,
            navigation: navigation, wheelPolicy: wheelPolicy, shortcuts: shortcuts, grid: grid, snapping: snapping, onNavigation: onNavigation,
            onSelection: onSelection.map { select in { point in select(point, displayed ?? CanvasPresentation(viewport: viewport, content: content, invalidation: invalidation)) } },
            background: { current in
                let requested = CanvasPresentation(viewport: current, content: content, invalidation: invalidation)
                MetalSurface(
                    MetalSurfaceContent(state: requested, program: program, cadence: mode.cadence, invalidation: invalidation), configuration: configuration, authoredColors: authoredColors,
                    pipelines: pipelines, onPresentation: { presentation in withTransaction(\.disablesAnimations, true) { presented = presentation } },
                    onStatusChange: { status in
                        isSurfaceActive =
                            switch status {
                            case .active: true
                            case .idle, .preparing, .paused, .faulted, .unavailable: false
                            }
                    }
                ).allowsHitTesting(false)
            }, content: { activeViewport in overlay(displayed ?? CanvasPresentation(viewport: activeViewport, content: content, invalidation: invalidation)) })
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
            default: throw RenderingError.cancelled
            }
        }
    }
}
