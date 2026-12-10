public import AppKit
public import CoreGraphics
public import Effects
internal import Foundation
public import MetalPipeline
public import Motion
public import SwiftUI
public import WindowLayout
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum ZonePreviewOrigin: Equatable, Sendable {
    case cursor(CGPoint? = nil)
    case windowFrame(CGRect)
    case targetCenter
}

public enum ZonePreviewCurve: Equatable, Sendable {
    case instant
    case linear
    case easeOut
    case spring(MotionScale.Token = .snappy)
    case cubicBezier(controlPoint1: CGPoint, controlPoint2: CGPoint)

    public func evaluate(at progress: Double, motionScale: MotionScale = .standard) -> Double {
        let t = progress.isFinite ? min(max(progress, 0), 1) : 1
        switch self {
            case .instant:
                return 1
            case .linear:
                return t
            case .easeOut:
                return CubicBezierCurve(c1x: 0, c1y: 0, c2x: 0.58, c2y: 1).solve(t)
            case .spring(let token):
                let spring = motionScale.spring(for: token) ?? .snappy
                return spring.value(target: 1, initialVelocity: 0, time: t * spring.settlingDuration)
            case .cubicBezier(let p1, let p2):
                return CubicBezierCurve(c1x: p1.x, c1y: p1.y, c2x: p2.x, c2y: p2.y).solve(t)
        }
    }

    public func duration(motionScale: MotionScale = .standard, policy: MotionPolicy = .system) -> TimeInterval {
        guard policy.permitsSpatialMotion else {
            return policy.permitsCrossfade ? motionScale.reducedDuration : 0
        }
        return switch self {
            case .instant: 0
            case .linear, .easeOut, .cubicBezier: 0.22
            case .spring(let token): motionScale.spring(for: token)?.settlingDuration ?? 0
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ZonePreviewConfiguration: Equatable, Sendable {
    public static let `default` = Self()

    public let appearance: ZoneAppearance
    public let origin: ZonePreviewOrigin
    public let curve: ZonePreviewCurve
    public let borderWidth: Float
    public let glowRadius: Float
    public let morphK: Float
    public let shadowFeather: Float
    public let hdrBoost: Float
    public let glassRimIntensity: Float
    public let continuousCorners: Bool
    public let cornerRadii: BezelRadii
    public let padding: CGFloat

    public init(
        appearance: ZoneAppearance = .glass,
        origin: ZonePreviewOrigin = .targetCenter,
        curve: ZonePreviewCurve = .spring(.snappy),
        borderWidth: Float = 1.5,
        glowRadius: Float = 14,
        morphK: Float = 24,
        shadowFeather: Float = 10,
        hdrBoost: Float = 0.2,
        glassRimIntensity: Float = 0.3,
        continuousCorners: Bool = true,
        cornerRadii: BezelRadii = .uniform(16),
        padding: CGFloat = 24,
    ) {
        self.appearance = appearance
        self.origin = origin
        self.curve = curve
        self.borderWidth = max(0, borderWidth)
        self.glowRadius = max(0, glowRadius)
        self.morphK = max(0, morphK)
        self.shadowFeather = max(0, shadowFeather)
        self.hdrBoost = max(0, hdrBoost)
        self.glassRimIntensity = max(0, glassRimIntensity)
        self.continuousCorners = continuousCorners
        self.cornerRadii = cornerRadii
        self.padding = max(0, padding)
    }
}

public struct ZonePreviewSnapshot: Equatable, Sendable {
    public let displayID: DisplayID
    public let canvasBounds: CGRect
    public let zoneRects: [CGRect]
    public let activeIndices: Set<Int>
    public let spannedIndices: Set<Int>
    public let guide: TilingGuideInstanceInput?

    public init(
        displayID: DisplayID,
        canvasBounds: CGRect,
        zoneRects: [CGRect],
        activeIndices: Set<Int> = [],
        spannedIndices: Set<Int> = [],
        guide: TilingGuideInstanceInput? = nil,
    ) {
        self.displayID = displayID
        self.canvasBounds = canvasBounds
        self.zoneRects = zoneRects
        self.activeIndices = activeIndices
        self.spannedIndices = spannedIndices
        self.guide = guide
    }

    public var isSpannedField: Bool {
        spannedIndices.count > 1
    }
}

public struct ZonePreviewTransitionState: Equatable, Sendable {
    public let displayID: DisplayID
    public let sourceRect: CGRect
    public let targetRect: CGRect
    public let snapImmediately: Bool

    public init(
        displayID: DisplayID,
        sourceRect: CGRect,
        targetRect: CGRect,
        snapImmediately: Bool,
    ) {
        self.displayID = displayID
        self.sourceRect = sourceRect
        self.targetRect = targetRect
        self.snapImmediately = snapImmediately
    }

    public func interpolatedRect(
        at progress: Double,
        curve: ZonePreviewCurve,
        motionScale: MotionScale = .standard,
    ) -> CGRect {
        guard !snapImmediately else { return targetRect }
        let factor = curve.evaluate(at: progress, motionScale: motionScale)
        return ZonePreviewGeometry.lerpRect(from: sourceRect, to: targetRect, t: factor)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class ZonePreviewOverlayController {
    public private(set) var snapshot: ZonePreviewSnapshot?
    public private(set) var transition: ZonePreviewTransitionState?
    public private(set) var isVisible = false

    private var configuration: ZonePreviewConfiguration
    private let panel: SurfacePanel<ZonePreviewOverlayView>

    public init(
        configuration: ZonePreviewConfiguration = .default,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping WindowSpaceBinder = { _ in },
    ) {
        self.configuration = configuration
        var profile = PanelArchetype.hud.profile
        profile.level = .floating
        profile.constrainToVisibleFrame = false
        profile.chrome.glassStyle = configuration.appearance == .glass ? .clear : nil
        profile.chrome.hasShadow = false
        self.panel = SurfacePanel(
            archetype: .hud,
            profileOverride: profile,
            makePanel: makePanel,
            spaceBinder: spaceBinder,
        ) {
            ZonePreviewOverlayView(snapshot: nil, transition: nil, configuration: configuration)
        }
    }

    public func makeSnapPresenter() -> ZonePreviewPresenter {
        { [weak self] appKitFrame, snap in
            guard let self else { return nil }
            presentSnap(frame: appKitFrame, snap: snap)
            return ZonePreviewHandle(
                update: { [weak self] nextFrame, nextSnap in
                    self?.presentSnap(frame: nextFrame, snap: nextSnap)
                },
                dismiss: { [weak self] in
                    self?.dismiss()
                },
            )
        }
    }

    public func presentSnap(
        frame appKitFrame: CGRect,
        snap: EdgeSnapState<CGDirectDisplayID>,
        referenceScreen: NSScreen? = nil,
    ) {
        let nextTransition = ZonePreviewGeometry.transition(
            previous: transition,
            nextDisplayID: snap.displayID,
            targetRect: appKitFrame,
            origin: configuration.origin,
            cursorLocation: NSEvent.mouseLocation,
        )
        let paddedBounds = appKitFrame.insetBy(dx: -configuration.padding, dy: -configuration.padding)
        let nextSnapshot = ZonePreviewSnapshot(
            displayID: snap.displayID,
            canvasBounds: paddedBounds,
            zoneRects: [appKitFrame],
            activeIndices: [0],
            spannedIndices: [],
        )
        present(snapshot: nextSnapshot, transition: nextTransition, referenceScreen: referenceScreen)
    }

    public func presentZones(
        layout: ZoneLayout,
        displayBounds: CGRect,
        displayID: DisplayID,
        activeIndices: Set<Int> = [],
        spannedIndices: Set<Int> = [],
        guide: TilingGuideInstanceInput? = nil,
        referenceScreen: NSScreen? = nil,
    ) {
        let zoneRects = layout.resolvedZoneRects(in: displayBounds)
        let targetUnion = ZonePreviewGeometry.combinedTargetRect(
            rects: zoneRects,
            spannedIndices: spannedIndices,
            activeIndices: activeIndices,
        ) ?? displayBounds
        let nextTransition = ZonePreviewGeometry.transition(
            previous: transition,
            nextDisplayID: displayID,
            targetRect: targetUnion,
            origin: configuration.origin,
            cursorLocation: NSEvent.mouseLocation,
        )
        let nextSnapshot = ZonePreviewSnapshot(
            displayID: displayID,
            canvasBounds: displayBounds,
            zoneRects: zoneRects,
            activeIndices: activeIndices,
            spannedIndices: spannedIndices,
            guide: guide,
        )
        present(snapshot: nextSnapshot, transition: nextTransition, referenceScreen: referenceScreen)
    }

    public func dismiss(animated: Bool = false) {
        isVisible = false
        transition = nil
        snapshot = nil
        panel.dismiss(reason: .programmatic, animated: animated)
    }

    private func present(
        snapshot nextSnapshot: ZonePreviewSnapshot,
        transition nextTransition: ZonePreviewTransitionState,
        referenceScreen: NSScreen?,
    ) {
        snapshot = nextSnapshot
        transition = nextTransition
        panel.updateContent(
            ZonePreviewOverlayView(
                snapshot: nextSnapshot,
                transition: nextTransition,
                configuration: configuration,
            )
        )
        let frame = nextSnapshot.canvasBounds
        if panel.isPresented {
            panel.updateFrame(at: .frame(frame), size: frame.size, referenceScreen: referenceScreen)
        } else {
            panel.show(at: .frame(frame), size: frame.size, referenceScreen: referenceScreen)
        }
        isVisible = true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ZonePreviewGeometry: Sendable {
    public static func initialRect(
        for targetRect: CGRect,
        origin: ZonePreviewOrigin,
        cursorLocation: CGPoint? = nil,
    ) -> CGRect {
        switch origin {
            case .cursor(let explicitPoint):
                let point = explicitPoint ?? cursorLocation ?? CGPoint(x: targetRect.midX, y: targetRect.midY)
                return CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
            case .windowFrame(let sourceFrame):
                return sourceFrame
            case .targetCenter:
                return CGRect(x: targetRect.midX - 2, y: targetRect.midY - 2, width: 4, height: 4)
        }
    }

    public static func transition(
        previous: ZonePreviewTransitionState?,
        nextDisplayID: DisplayID,
        targetRect: CGRect,
        origin: ZonePreviewOrigin,
        cursorLocation: CGPoint? = nil,
    ) -> ZonePreviewTransitionState {
        guard let previous else {
            return ZonePreviewTransitionState(
                displayID: nextDisplayID,
                sourceRect: initialRect(for: targetRect, origin: origin, cursorLocation: cursorLocation),
                targetRect: targetRect,
                snapImmediately: false,
            )
        }
        let crossedDisplay = previous.displayID != nextDisplayID
        return ZonePreviewTransitionState(
            displayID: nextDisplayID,
            sourceRect: crossedDisplay ? targetRect : previous.targetRect,
            targetRect: targetRect,
            snapImmediately: crossedDisplay,
        )
    }

    public static func combinedTargetRect(
        rects: [CGRect],
        spannedIndices: Set<Int>,
        activeIndices: Set<Int>,
    ) -> CGRect? {
        let preferred = !spannedIndices.isEmpty ? spannedIndices : activeIndices
        let selected = preferred.sorted().compactMap { index in rects.indices.contains(index) ? rects[index] : nil }
        guard let first = selected.first else { return nil }
        return selected.dropFirst().reduce(first) { partial, rect in partial.union(rect) }
    }

    public static func lerpRect(from start: CGRect, to end: CGRect, t: Double) -> CGRect {
        let clamped = CGFloat(t.isFinite ? t : 1)
        return CGRect(
            x: start.minX + (end.minX - start.minX) * clamped,
            y: start.minY + (end.minY - start.minY) * clamped,
            width: max(1, start.width + (end.width - start.width) * clamped),
            height: max(1, start.height + (end.height - start.height) * clamped),
        )
    }

    public static func makeZonePassInput(
        snapshot: ZonePreviewSnapshot,
        interpolatedSingleZoneRect: CGRect?,
        viewport: HUDOverlayViewport,
        context: EffectContext,
        configuration: ZonePreviewConfiguration,
        reduceMotion: Bool,
        progress: Float,
    ) -> ZonePassInput {
        let baseFlags: ZonePassFlags = [
            configuration.continuousCorners ? .continuousCorners : [],
            reduceMotion ? .reduceMotion : [],
            context.reduceTransparency ? .reduceTransparency : [],
        ].reduce(into: ZonePassFlags()) { partial, flag in partial.formUnion(flag) }

        let instances: [ZoneInstanceInput] = snapshot.zoneRects.enumerated().map { index, zoneRect in
            let effectiveRect =
                if snapshot.zoneRects.count == 1, let interpolated = interpolatedSingleZoneRect {
                    interpolated
                } else {
                    zoneRect
                }
            let localRect = CGRect(
                x: effectiveRect.minX - snapshot.canvasBounds.minX,
                y: snapshot.canvasBounds.maxY - effectiveRect.maxY,
                width: effectiveRect.width,
                height: effectiveRect.height,
            )
            let isActive = snapshot.activeIndices.contains(index)
            let isSpanned = snapshot.spannedIndices.contains(index)
            let zoneFlags: ZonePassFlags = [
                baseFlags,
                isActive ? .active : [],
                isSpanned ? .spanned : [],
            ].reduce(into: ZonePassFlags()) { partial, flag in partial.formUnion(flag) }

            return ZoneInstanceInput(
                bounds: localRect,
                fillColor: isActive || isSpanned ? context.theme.selection : context.theme.panel,
                accentColor: context.theme.accent,
                borderColor: isActive || isSpanned ? context.theme.accent : context.theme.border,
                cornerRadii: configuration.cornerRadii,
                borderWidth: configuration.borderWidth,
                glowRadius: isActive || isSpanned ? configuration.glowRadius : 0,
                progress: progress,
                flags: zoneFlags,
            )
        }

        return ZonePassInput(
            viewport: viewport,
            glowColor: context.theme.accent,
            shadowColor: context.theme.shadow,
            instances: instances,
            morphK: configuration.morphK,
            shadowFeather: configuration.shadowFeather,
            hdrBoost: configuration.hdrBoost,
            glassRimIntensity: configuration.glassRimIntensity,
            appearance: configuration.appearance,
            flags: baseFlags,
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ZonePreviewOverlayView: View {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme) private var theme

    private let snapshot: ZonePreviewSnapshot?
    private let transition: ZonePreviewTransitionState?
    private let configuration: ZonePreviewConfiguration

    @State private var animationStart: CFTimeInterval = CACurrentMediaTime()

    public init(
        snapshot: ZonePreviewSnapshot?,
        transition: ZonePreviewTransitionState? = nil,
        configuration: ZonePreviewConfiguration = .default,
    ) {
        self.snapshot = snapshot
        self.transition = transition
        self.configuration = configuration
    }

    public var body: some View {
        Group {
            if let snapshot {
                HUDMetalCanvas(configuration: HUDPasses.makeSurfaceConfiguration()) { graph, drawable, drawableSize, timestamp, context, budget throws(MetalPipelineError) in
                    let target = drawable.texture
                    let device = target.device
                    let viewport = HUDOverlayViewport(drawableSize: drawableSize, pointSize: snapshot.canvasBounds.size)
                    let duration = configuration.curve.duration(motionScale: theme.motion, policy: motionPolicy)
                    let rawProgress: Double = duration > 0 ? min(max((timestamp - animationStart) / duration, 0), 1) : 1
                    let activeRect = transition?.interpolatedRect(
                        at: rawProgress,
                        curve: configuration.curve,
                        motionScale: theme.motion,
                    )
                    let passInput = ZonePreviewGeometry.makeZonePassInput(
                        snapshot: snapshot,
                        interpolatedSingleZoneRect: activeRect,
                        viewport: viewport,
                        context: context,
                        configuration: configuration,
                        reduceMotion: !motionPolicy.permitsSpatialMotion || !budget.permitsShaders,
                        progress: 1,
                    )
                    let isSpanned = snapshot.isSpannedField
                    let zonePass: HUDShaderPass =
                        isSpanned
                        ? .zoneField(appearance: configuration.appearance)
                        : .zoneQuad(appearance: configuration.appearance)
                    if let zonePipeline = HUDPipelineRegistry.shared.cachedPipeline(
                        for: zonePass,
                        pixelFormat: target.pixelFormat,
                        device: device,
                    ) {
                        try HUDPasses.encodeZoneOverlay(
                            passInput,
                            spannedField: isSpanned,
                            pipeline: zonePipeline,
                            target: target,
                            into: &graph,
                        )
                    }
                    if let guide = snapshot.guide,
                        let guidePipeline = HUDPipelineRegistry.shared.cachedPipeline(
                            for: .tilingGuide(kind: guide.kind),
                            pixelFormat: target.pixelFormat,
                            device: device,
                        )
                    {
                        try HUDPasses.encodeTilingGuides(
                            viewport: viewport,
                            guides: [guide],
                            pipeline: guidePipeline,
                            target: target,
                            into: &graph,
                        )
                    }
                }
                .onChange(of: transition) { _, _ in
                    animationStart = CACurrentMediaTime()
                }
            }
        }
    }
}
