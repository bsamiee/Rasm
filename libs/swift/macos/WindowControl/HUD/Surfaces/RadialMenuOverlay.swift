public import AppKit
internal import Appearance
public import CoreGraphics
public import Effects
internal import Foundation
internal import MetalPipeline
internal import Motion
internal import QuartzCore
public import SwiftUI
public import WindowLayout
public import Windowing

// --- [MODELS] --------------------------------------------------------------------------

public struct RadialMenuSlotDescriptor: Equatable, Hashable, Sendable {
    public let systemImage: String
    public let title: String

    public init(systemImage: String, title: String) {
        self.systemImage = systemImage
        self.title = title
    }
}

public struct RadialMenuOverlayConfiguration: Equatable, Sendable {
    public static let `default` = Self()

    public let size: CGSize
    public let cornerRadius: CGFloat
    public let thickness: CGFloat
    public let borderWidth: CGFloat
    public let rimIntensity: Float
    public let rippleAmplitude: Float
    public let hdrBoost: Float
    public let entryScale: Float
    public let segmentCount: UInt32
    public let lockRadialMenuToCenter: Bool
    public let hideOnNoSelection: Bool
    public let fillRing: Bool
    public let metrics: RadialMetrics

    public init(
        size: CGSize = CGSize(width: 180, height: 180),
        cornerRadius: CGFloat = 40,
        thickness: CGFloat = 22,
        borderWidth: CGFloat = 1,
        rimIntensity: Float = 0.45,
        rippleAmplitude: Float = 0.35,
        hdrBoost: Float = 0.15,
        entryScale: Float = 0.84,
        segmentCount: UInt32 = 48,
        lockRadialMenuToCenter: Bool = false,
        hideOnNoSelection: Bool = false,
        fillRing: Bool = false,
        metrics: RadialMetrics = .standard,
    ) {
        self.size = CGSize(width: max(64, size.width), height: max(64, size.height))
        self.cornerRadius = min(max(cornerRadius, 30), 50)
        self.thickness = min(max(thickness, 10), 35)
        self.borderWidth = max(0, borderWidth)
        self.rimIntensity = max(0, rimIntensity)
        self.rippleAmplitude = max(0, rippleAmplitude)
        self.hdrBoost = max(0, hdrBoost)
        self.entryScale = min(max(entryScale, 0.1), 1)
        self.segmentCount = max(segmentCount, 3)
        self.lockRadialMenuToCenter = lockRadialMenuToCenter
        self.hideOnNoSelection = hideOnNoSelection
        self.fillRing = fillRing
        self.metrics = metrics
    }
}

public struct RadialMenuPalette: Equatable, Sendable {
    public let primary: SIMD4<Float>
    public let secondary: SIMD4<Float>
    public let border: SIMD4<Float>
    public let glow: SIMD4<Float>

    public init(
        primary: SIMD4<Float>,
        secondary: SIMD4<Float>,
        border: SIMD4<Float>,
        glow: SIMD4<Float>,
    ) {
        self.primary = primary
        self.secondary = secondary
        self.border = border
        self.glow = glow
    }

    public static func from(_ context: EffectContext) -> Self {
        Self(
            primary: context.theme.accent,
            secondary: context.theme.selection,
            border: context.theme.border,
            glow: context.theme.accent,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class RadialMenuOverlayController {
    public private(set) var state: RadialState?
    public private(set) var pointer: CGPoint = .zero
    public private(set) var isCenterSelected = false
    public private(set) var isVisible = false

    private var configuration: RadialMenuOverlayConfiguration
    private var slots: [Int: RadialMenuSlotDescriptor]
    private var centerDescriptor: RadialMenuSlotDescriptor
    private var onLeftClick: (@MainActor () -> Void)?
    private let panel: SurfacePanel<RadialMenuOverlayView>

    public init(
        configuration: RadialMenuOverlayConfiguration = .default,
        slots: [Int: RadialMenuSlotDescriptor] = [:],
        centerDescriptor: RadialMenuSlotDescriptor = RadialMenuSlotDescriptor(systemImage: "macwindow", title: "Window"),
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live,
        onLeftClick: (@MainActor () -> Void)? = nil,
    ) {
        self.configuration = configuration
        self.slots = slots
        self.centerDescriptor = centerDescriptor
        self.onLeftClick = onLeftClick
        self.panel = SurfacePanel(
            archetype: .hud,
            profileOverride: Self.makeProfile(for: configuration),
            makePanel: makePanel,
            spaceBinder: spaceBinder,
            presenter: presenter,
        ) {
            RadialMenuOverlayView(
                state: nil,
                pointer: .zero,
                isCenterSelected: false,
                configuration: configuration,
                slots: slots,
                centerDescriptor: centerDescriptor,
                onLeftClick: onLeftClick,
            )
        }
    }

    private static func makeProfile(for configuration: RadialMenuOverlayConfiguration) -> PanelProfile {
        .hudOverlay(
            level: .statusBar,
            glassStyle: .clear,
            cornerPolicy: .fixed(configuration.cornerRadius),
            interactive: true,
        )
    }

    private func currentView() -> RadialMenuOverlayView {
        RadialMenuOverlayView(
            state: state,
            pointer: pointer,
            isCenterSelected: isCenterSelected,
            configuration: configuration,
            slots: slots,
            centerDescriptor: centerDescriptor,
            onLeftClick: onLeftClick,
        )
    }

    public func show(
        state: RadialState,
        pointer: CGPoint,
        displayBounds: CGRect,
        isCenterSelected: Bool = false,
        referenceScreen: NSScreen? = nil,
    ) {
        self.state = state
        self.pointer = pointer
        self.isCenterSelected = isCenterSelected
        guard RadialMenuGeometry.shouldShow(state: state, isCenterSelected: isCenterSelected, configuration: configuration) else {
            hide(animated: false)
            return
        }
        let origin = RadialMenuGeometry.resolvedOrigin(
            requested: state.origin,
            in: displayBounds,
            configuration: configuration,
        )
        let frame = CGRect(
            x: origin.x - configuration.size.width * 0.5,
            y: origin.y - configuration.size.height * 0.5,
            width: configuration.size.width,
            height: configuration.size.height,
        )
        panel.updateContent(currentView())
        panel.presentOrUpdate(frame: frame, referenceScreen: referenceScreen)
        isVisible = true
    }

    public func updateConfiguration(
        _ configuration: RadialMenuOverlayConfiguration,
        slots: [Int: RadialMenuSlotDescriptor]? = nil,
        centerDescriptor: RadialMenuSlotDescriptor? = nil,
        onLeftClick: (@MainActor () -> Void)? = nil,
    ) {
        self.configuration = configuration
        if let slots { self.slots = slots }
        if let centerDescriptor { self.centerDescriptor = centerDescriptor }
        if let onLeftClick { self.onLeftClick = onLeftClick }
        panel.applyProfile(Self.makeProfile(for: configuration))
        if isVisible, state != nil {
            panel.updateContent(currentView())
        }
    }

    public func hide(animated: Bool = true) {
        isVisible = false
        panel.dismiss(reason: .programmatic, animated: animated)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RadialMenuGeometry: Sendable {
    private static let sectorFeatherRatio: Float = 0.96

    public static func resolvedOrigin(
        requested: CGPoint,
        in displayBounds: CGRect,
        configuration: RadialMenuOverlayConfiguration,
    ) -> CGPoint {
        guard !configuration.lockRadialMenuToCenter else {
            return CGPoint(x: displayBounds.midX, y: displayBounds.midY)
        }
        let clampRadius = max(configuration.metrics.outerRadius, min(configuration.size.width, configuration.size.height) * 0.5)
        return RadialGeometry.clampedOrigin(requested, outerRadius: clampRadius, in: displayBounds)
    }

    public static func shouldShow(
        state: RadialState,
        isCenterSelected: Bool,
        configuration: RadialMenuOverlayConfiguration,
    ) -> Bool {
        guard !state.cancelled else { return false }
        return !configuration.hideOnNoSelection || state.currentSlot != nil || isCenterSelected
    }

    public static func sectorAxis(forSlot slotIndex: Int, slotCount: Int) -> SIMD2<Float> {
        let count = max(1, slotCount)
        let angleRadians = (2.0 * Double.pi * Double(slotIndex)) / Double(count)
        return SIMD2(Float(sin(angleRadians)), Float(-cos(angleRadians)))
    }

    public static func sectorArc(slotCount: Int) -> SIMD2<Float> {
        let halfStep = Double.pi / Double(max(1, slotCount))
        let halfCos = Float(cos(halfStep))
        return SIMD2(halfCos * sectorFeatherRatio, halfCos)
    }

    public static func makePassInput(
        state: RadialState,
        pointer: CGPoint,
        isCenterSelected: Bool,
        viewport: HUDOverlayViewport,
        palette: RadialMenuPalette,
        configuration: RadialMenuOverlayConfiguration = .default,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false,
        time: Float = 0,
        progress: Float = 1,
    ) -> RadialMenuPassInput? {
        guard shouldShow(state: state, isCenterSelected: isCenterSelected, configuration: configuration) else {
            return nil
        }
        let halfMin = Float(min(viewport.size.width, viewport.size.height)) * 0.5
        let outerRadius = min(Float(configuration.metrics.outerRadius), max(24, halfMin - Float(configuration.borderWidth) - 2))
        let deadzone = min(Float(configuration.metrics.deadzoneRadius), outerRadius * 0.45)
        let innerRadius = max(deadzone, outerRadius - Float(configuration.thickness))
        let center = SIMD2<Float>(Float(viewport.size.width) * 0.5, Float(viewport.size.height) * 0.5)
        let localPointer = SIMD2<Float>(
            center.x + Float(pointer.x - state.origin.x),
            center.y + Float(pointer.y - state.origin.y),
        )
        let axis = state.currentSlot.map { slot in sectorAxis(forSlot: slot, slotCount: state.slotCount) } ?? SIMD2(0, -1)
        let arc = sectorArc(slotCount: state.slotCount)
        let flags: RadialMenuPassFlags = (reduceMotion ? RadialMenuPassFlags.reduceMotion : [])
            .union(reduceTransparency ? .reduceTransparency : [])
            .union(state.currentSlot != nil ? .hasSelection : [])
            .union(configuration.fillRing ? .fillRing : [])
            .union(isCenterSelected ? .centerSelected : [])

        return RadialMenuPassInput(
            viewport: viewport,
            primaryColor: palette.primary,
            secondaryColor: palette.secondary,
            borderColor: palette.border,
            glowColor: palette.glow,
            center: center,
            pointer: localPointer,
            sectorAxis: axis,
            sectorArc: arc,
            innerRadius: innerRadius,
            outerRadius: outerRadius,
            cornerRadius: Float(min(configuration.cornerRadius, CGFloat(outerRadius))),
            borderWidth: Float(configuration.borderWidth),
            deadzoneRadius: deadzone,
            ringStepWidth: Float(configuration.metrics.ringStepWidth),
            rimIntensity: configuration.rimIntensity,
            rippleAmplitude: configuration.rippleAmplitude,
            time: time,
            progress: progress,
            hdrBoost: configuration.hdrBoost,
            entryScale: configuration.entryScale,
            ringIndex: UInt32(max(0, state.ringIndex)),
            maxVisitedRing: UInt32(max(0, state.maxVisitedRing)),
            segmentCount: configuration.segmentCount,
            flags: flags,
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RadialMenuOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme
    @State private var appearTimestamp: CFTimeInterval = CACurrentMediaTime()

    private let state: RadialState?
    private let pointer: CGPoint
    private let isCenterSelected: Bool
    private let configuration: RadialMenuOverlayConfiguration
    private let slots: [Int: RadialMenuSlotDescriptor]
    private let centerDescriptor: RadialMenuSlotDescriptor
    private let onLeftClick: (@MainActor () -> Void)?

    public init(
        state: RadialState?,
        pointer: CGPoint,
        isCenterSelected: Bool = false,
        configuration: RadialMenuOverlayConfiguration = .default,
        slots: [Int: RadialMenuSlotDescriptor] = [:],
        centerDescriptor: RadialMenuSlotDescriptor = RadialMenuSlotDescriptor(systemImage: "macwindow", title: "Window"),
        onLeftClick: (@MainActor () -> Void)? = nil,
    ) {
        self.state = state
        self.pointer = pointer
        self.isCenterSelected = isCenterSelected
        self.configuration = configuration
        self.slots = slots
        self.centerDescriptor = centerDescriptor
        self.onLeftClick = onLeftClick
    }

    private var activeDescriptor: RadialMenuSlotDescriptor {
        state?.currentSlot.flatMap { slot in slots[slot] } ?? centerDescriptor
    }

    private var isDisplayed: Bool {
        state.map { current in
            RadialMenuGeometry.shouldShow(state: current, isCenterSelected: isCenterSelected, configuration: configuration)
        } ?? false
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: configuration.cornerRadius, style: .continuous)
        let startTime = appearTimestamp
        let entrySpring = theme.motion.spring(for: .snappy)
        let allowsSpatialMotion = motionPolicy.permitsSpatialMotion
        ZStack {
            if isDisplayed, let state {
                HUDMetalCanvas { graph, drawable, drawableSize, timestamp, context, budget throws(MetalPipelineError) in
                    let target = drawable.texture
                    let device = target.device
                    guard
                        let pipeline = HUDPipelineRegistry.shared.cachedPipeline(
                            for: .radialMenu,
                            pixelFormat: target.pixelFormat,
                            device: device,
                        )
                    else { return }
                    let viewport = HUDOverlayViewport(drawableSize: drawableSize, pointSize: configuration.size)
                    let permitsMotion = allowsSpatialMotion && budget.permitsShaders
                    let elapsed = max(0, timestamp - startTime)
                    let entryProgress: Float =
                        if permitsMotion, let entrySpring {
                            Float(min(1, max(0, entrySpring.value(target: 1.0, time: elapsed))))
                        } else {
                            1
                        }
                    guard
                        let input = RadialMenuGeometry.makePassInput(
                            state: state,
                            pointer: pointer,
                            isCenterSelected: isCenterSelected,
                            viewport: viewport,
                            palette: RadialMenuPalette.from(context),
                            configuration: configuration,
                            reduceMotion: !permitsMotion,
                            reduceTransparency: context.reduceTransparency,
                            time: Float(timestamp),
                            progress: entryProgress,
                        )
                    else { return }
                    try HUDPasses.encodeRadialMenu(input, pipeline: pipeline, target: target, into: &graph)
                }

                Image(systemName: activeDescriptor.systemImage)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(theme.colors.primary)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.drawOn, isActive: isCenterSelected && allowsSpatialMotion)
                    .accessibilityLabel(Text(activeDescriptor.title))
            }
        }
        .frame(width: configuration.size.width, height: configuration.size.height)
        .contentShape([.interaction, .focusEffect], shape)
        .onChange(of: isDisplayed) { _, displayed in
            if displayed {
                appearTimestamp = CACurrentMediaTime()
            }
        }
        .onTapGesture {
            onLeftClick?()
        }
        .accessibilityAddTraits(.isButton)
    }
}
