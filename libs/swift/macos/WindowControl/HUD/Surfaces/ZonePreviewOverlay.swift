public import AppKit
internal import Appearance
internal import Effects
internal import Errors
public import Foundation
public import Interaction
public import Motion
internal import ShaderLayout
public import SwiftUI
public import Tagged
public import WindowLayout
public import WindowServer
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum ZonePreviewOrigin: Equatable, Sendable {
    case cursor(CGPoint? = nil)
    case windowFrame(CGRect)
    case targetCenter

    func frame(for target: CGRect, cursor: CGPoint?) -> CGRect {
        let center = CGPoint(x: target.midX, y: target.midY)
        return switch self {
        case .cursor(let point): CGRect(origin: point ?? cursor ?? center, size: .zero).insetBy(dx: -1, dy: -1)
        case .windowFrame(let frame): frame
        case .targetCenter: CGRect(origin: center, size: .zero).insetBy(dx: -2, dy: -2)
        }
    }
}

public enum ZonePreviewCurve: Equatable, Sendable {
    case spring(MotionScale.Token)
    case timing(UnitCurve, duration: TimeInterval = 0.22)

    func animation(in scale: MotionScale) -> Animation? {
        switch self {
        case .spring(let token): scale.animation(for: token)
        case .timing(let curve, let duration): scale.animation(curve, duration: duration)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ZonePreviewConfiguration: Equatable, Sendable {
    public var appearance = ZoneAppearance.glass
    public var origin = ZonePreviewOrigin.targetCenter
    public var curve = ZonePreviewCurve.spring(.snappy)
    public var borderWidth: Float = 1.5
    public var glowRadius: Float = 14
    public var morphK: Float = 24
    public var shadowFeather: Float = 10
    public var hdrBoost: Float = 0.2
    public var glassRimIntensity: Float = 0.3
    public var continuousCorners = true
    public var cornerRadii = BezelRadii.uniform(16)
    public var padding: CGFloat = 24

    public init() {}
}

public struct ZonePreviewSnapshot: Equatable, Sendable {
    public let displayID: DisplayFrame.ID
    public let canvasBounds: CGRect
    public let zoneRects: [CGRect]
    public let activeIndices: Set<Int>
    public var spannedIndices: Set<Int> = []
    var guide: TilingGuideInstanceInput?

    var target: CGRect {
        let union = (spannedIndices.isEmpty ? activeIndices : spannedIndices).filter(zoneRects.indices.contains).reduce(CGRect.null) { union, index in union.union(zoneRects[index]) }
        return union.isNull ? canvasBounds : union
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class ZonePreviewOverlayController {
    private let configuration: ZonePreviewConfiguration
    private let panel: SurfacePanel<ZonePreviewOverlayView?>
    private var entrance: (id: UUID, displayID: DisplayFrame.ID, frame: CGRect)?

    public var isVisible: Bool { panel.isPresented }

    public init(
        configuration: ZonePreviewConfiguration = ZonePreviewConfiguration(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live
    ) {
        self.configuration = configuration
        self.panel = SurfacePanel(archetype: .hud, profileOverride: .hudOverlay(), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) { ZonePreviewOverlayView?.none }
    }

    public func makeSnapPresenter(cursorLocation: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation }) -> @MainActor @Sendable (CGRect, EdgeSnapState) -> ZonePreviewHandle? {
        let inset = -max(0, configuration.padding)
        let handle = ZonePreviewHandle(
            update: { [self] frame, snap in
                let zone = frame.applying(.quartzToAppKit)
                present(
                    ZonePreviewSnapshot(displayID: snap.displayID, canvasBounds: zone.insetBy(dx: inset, dy: inset), zoneRects: [zone], activeIndices: [0]),
                    cursor: cursorLocation().applying(.quartzToAppKit))
            }, dismiss: { [self] in dismiss() })
        return { frame, snap in
            handle.update(frame, snap)
            return handle
        }
    }

    func present(_ snapshot: ZonePreviewSnapshot, cursor: CGPoint?) {
        let current =
            switch entrance {
            case let shown? where shown.displayID == snapshot.displayID: shown
            case .some: (id: UUID(), displayID: snapshot.displayID, frame: snapshot.target)
            case nil: (id: UUID(), displayID: snapshot.displayID, frame: configuration.origin.frame(for: snapshot.target, cursor: cursor))
            }
        entrance = current
        panel.updateContent(ZonePreviewOverlayView(snapshot: snapshot, configuration: configuration, entrance: current))
        panel.show(at: .frame(snapshot.canvasBounds.applying(.quartzToAppKit)))
    }

    public func dismiss(animated: Bool = false) {
        entrance = nil
        panel.dismiss(animated: animated)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ZonePreviewOverlayView: View {
    @Environment(\.theme) private var theme
    @State private var entered: UUID?

    let snapshot: ZonePreviewSnapshot
    let configuration: ZonePreviewConfiguration
    let entrance: (id: UUID, displayID: DisplayFrame.ID, frame: CGRect)

    var body: some View {
        let hasEntered = entered == entrance.id
        let zone = hasEntered ? snapshot.target : entrance.frame
        ZonePreviewCanvas(zone: zone, snapshot: snapshot, configuration: configuration).motionAnimation(hasEntered ? configuration.curve.animation(in: theme.motion) : nil, value: zone, fallback: .cut)
            .onChange(of: entrance.id, initial: true) { entered = entrance.id }
    }
}

@Animatable private struct ZonePreviewCanvas: View {
    var zone: CGRect
    let snapshot: ZonePreviewSnapshot
    let configuration: ZonePreviewConfiguration

    var body: some View {
        HUDMetalCanvas { _, context, _ in
            let (theme, canvas) = (context.theme, snapshot.canvasBounds)
            let flags: rasm_zone_flags = [configuration.continuousCorners ? .continuous_corners : [], context.reduceTransparency ? .reduce_transparency : []]
            let instances: [ZoneInstanceInput] = (snapshot.zoneRects.count == 1 ? [zone] : snapshot.zoneRects).enumerated().map { index, rect in
                let state: rasm_zone_flags = [snapshot.activeIndices.contains(index) ? .active : [], snapshot.spannedIndices.contains(index) ? .spanned : []]
                let (fill, border, glow): (SIMD4<Float>, SIMD4<Float>, Float) = state.isEmpty ? (theme.panel, theme.border, 0) : (theme.selection, theme.accent, max(0, configuration.glowRadius))
                return ZoneInstanceInput(
                    bounds: rect.flippedTopLeft(in: canvas), fillColor: fill, accentColor: theme.accent, borderColor: border, cornerRadii: configuration.cornerRadii,
                    borderWidth: max(0, configuration.borderWidth), glowRadius: glow, flags: flags.union(state))
            }
            let input = ZonePassInput(
                glowColor: theme.accent, shadowColor: theme.shadow, instances: instances, morphK: max(0, configuration.morphK), shadowFeather: max(0, configuration.shadowFeather),
                hdrBoost: max(0, configuration.hdrBoost), glassRimIntensity: max(0, configuration.glassRimIntensity), appearance: configuration.appearance, flags: flags)
            return [snapshot.spannedIndices.count > 1 ? .zoneField(input) : .zoneQuads(input), .tilingGuides(snapshot.guide.map { guide in [guide] } ?? [])]
        }
    }
}
