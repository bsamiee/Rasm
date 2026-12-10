public import AppKit
public import CoreGraphics
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum TabletPointerSource: Hashable, Sendable {
    case primaryMouse
    case tablet(deviceID: Int)
}

public enum TabletPointingDevice: Hashable, CaseIterable, Sendable {
    case unknown
    case pen
    case cursor
    case eraser

    public init(_ deviceType: NSEvent.PointingDeviceType) {
        switch deviceType {
            case .pen: self = .pen
            case .cursor: self = .cursor
            case .eraser: self = .eraser
            case .unknown: self = .unknown
            @unknown default: self = .unknown
        }
    }

    public var isInkingCapable: Bool {
        self == .pen || self == .unknown
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct TabletProximity: Equatable, Sendable {
    public let deviceID: Int
    public let isEntering: Bool
    public let deviceType: TabletPointingDevice
    public let capabilityMask: Int

    public init(
        deviceID: Int,
        isEntering: Bool,
        deviceType: TabletPointingDevice,
        capabilityMask: Int = 0,
    ) {
        self.deviceID = deviceID
        self.isEntering = isEntering
        self.deviceType = deviceType
        self.capabilityMask = capabilityMask
    }

    public init?(event: NSEvent) {
        guard event.type == .tabletProximity else { return nil }
        self.init(
            deviceID: event.deviceID,
            isEntering: event.isEnteringProximity,
            deviceType: TabletPointingDevice(event.pointingDeviceType),
            capabilityMask: event.capabilityMask,
        )
    }

    public var isInkingDevice: Bool {
        !isEntering || deviceType.isInkingCapable
    }
}

public struct TabletProximityTracker: Equatable, Sendable {
    public private(set) var nonInkingDevices: Set<Int> = []

    public init() {}

    public func isAllowed(_ source: TabletPointerSource) -> Bool {
        switch source {
            case .primaryMouse: true
            case .tablet(let deviceID): !nonInkingDevices.contains(deviceID)
        }
    }

    @discardableResult
    public mutating func receive(_ proximity: TabletProximity) -> Bool {
        if proximity.isEntering, !proximity.deviceType.isInkingCapable {
            nonInkingDevices.insert(proximity.deviceID)
            return false
        }
        nonInkingDevices.remove(proximity.deviceID)
        return true
    }
}

public struct TabletSample: Equatable, Sendable {
    public enum Phase: Equatable, Hashable, Sendable {
        case began
        case changed
        case ended
        case cancelled
    }

    public let source: TabletPointerSource
    public let location: CGPoint
    public let timestamp: TimeInterval
    public let pressure: CGFloat
    public let tilt: CGPoint
    public let azimuth: CGFloat?
    public let altitude: CGFloat
    public let rotation: CGFloat
    public let tangentialPressure: CGFloat
    public let tabletPosition: SIMD2<Int>?

    public init?(
        source: TabletPointerSource,
        location: CGPoint,
        timestamp: TimeInterval,
        pressure: CGFloat = 1,
        tilt: CGPoint = .zero,
        azimuthVector: CGPoint = .zero,
        rotation: CGFloat = 0,
        tangentialPressure: CGFloat = 0,
        tabletPosition: SIMD2<Int>? = nil,
    ) {
        guard location.isFinite,
            timestamp.isFinite, timestamp >= 0,
            pressure.isFinite,
            tilt.isFinite,
            azimuthVector.isFinite,
            rotation.isFinite,
            tangentialPressure.isFinite
        else { return nil }

        self.source = source
        self.location = location
        self.timestamp = timestamp
        self.tabletPosition = tabletPosition
        switch source {
            case .primaryMouse:
                self.pressure = 1
                self.tilt = .zero
                self.azimuth = nil
                self.altitude = .pi / 2
                self.rotation = 0
                self.tangentialPressure = 0
            case .tablet:
                let inclination = min(1, hypot(tilt.x, tilt.y))
                let signedAngle = azimuthVector == .zero ? nil : atan2(azimuthVector.y, azimuthVector.x)
                self.pressure = min(max(pressure, 0), 1)
                self.tilt = tilt
                self.azimuth = signedAngle.map { angle in angle < 0 ? angle + 2 * .pi : angle }
                self.altitude = (1 - inclination) * .pi / 2
                self.rotation = rotation
                self.tangentialPressure = min(max(tangentialPressure, -1), 1)
        }
    }

    @MainActor
    public init?(
        event: NSEvent,
        in view: NSView,
        source: TabletPointerSource,
        lastSample: Self? = nil,
    ) {
        if source == .primaryMouse {
            self.init(source: source, location: view.convert(event.locationInWindow, from: nil), timestamp: event.timestamp)
            return
        }
        let isTabletPoint =
            switch event.type {
                case .tabletPoint: true
                case .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                    .rightMouseDown, .rightMouseDragged, .rightMouseUp,
                    .otherMouseDown, .otherMouseDragged, .otherMouseUp:
                    event.subtype == .tabletPoint
                default: false
            }
        guard isTabletPoint else { return nil }
        let tabletPosition = SIMD2(event.absoluteX, event.absoluteY)
        let location: CGPoint? =
            switch event.type {
                case .tabletPoint: lastSample.flatMap { sample in sample.tabletPosition == tabletPosition ? sample.location : nil }
                default: view.convert(event.locationInWindow, from: nil)
            }
        guard let location else { return nil }
        let origin = view.convert(CGPoint.zero, from: nil)
        let tilt = event.tilt
        let tip = view.convert(tilt, from: nil)
        self.init(
            source: source,
            location: location,
            timestamp: event.timestamp,
            pressure: CGFloat(event.pressure),
            tilt: tilt,
            azimuthVector: CGPoint(x: tip.x - origin.x, y: tip.y - origin.y),
            rotation: CGFloat(event.rotation),
            tangentialPressure: CGFloat(event.tangentialPressure),
            tabletPosition: tabletPosition,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class TabletInputView: NSView {
    // --- [STATE]

    public var isInputEnabled = true {
        didSet {
            if !isInputEnabled { cancelActiveStroke() }
        }
    }

    public var isTransparentToHitTesting = false
    public var onSample: (@MainActor (TabletSample.Phase, TabletSample?) -> Void)?
    public var onProximity: (@MainActor (TabletProximity) -> Void)?

    private var proximityTracker = TabletProximityTracker()
    private var activeSource: TabletPointerSource?
    private var lastSample: TabletSample?
    private var windowResignation: NotificationCenter.ObservationToken?

    // --- [GEOMETRY]

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        isTransparentToHitTesting ? nil : super.hitTest(point)
    }

    // --- [LIFECYCLE]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== (unsafe window) {
            windowResignation = nil
            proximityTracker = TabletProximityTracker()
            cancelActiveStroke()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowResignation = (unsafe window).map { window in
            NotificationCenter.default.addObserver(of: window, for: .didResignKey) { [weak self] _ in
                self?.cancelActiveStroke()
            }
        }
    }

    public override func viewDidHide() {
        cancelActiveStroke()
        super.viewDidHide()
    }

    // --- [EVENTS]

    public override func mouseDown(with event: NSEvent) {
        guard isInputEnabled, event.type == .leftMouseDown,
            let source = capturedSource(for: event),
            activeSource == nil || activeSource == source,
            source == .primaryMouse || event.buttonMask.contains(.penTip),
            let sample = TabletSample(event: event, in: self, source: source),
            bounds.contains(sample.location)
        else {
            super.mouseDown(with: event)
            return
        }
        activeSource = source
        lastSample = sample
        onSample?(.began, sample)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isInputEnabled, event.type == .leftMouseDragged,
            let source = capturedSource(for: event), source == activeSource,
            let sample = TabletSample(event: event, in: self, source: source, lastSample: lastSample)
        else {
            super.mouseDragged(with: event)
            return
        }
        lastSample = sample
        onSample?(.changed, sample)
    }

    public override func tabletPoint(with event: NSEvent) {
        guard isInputEnabled, event.type == .tabletPoint,
            let source = capturedSource(for: event), source == activeSource,
            let sample = TabletSample(event: event, in: self, source: source, lastSample: lastSample)
        else {
            super.tabletPoint(with: event)
            return
        }
        switch (!event.buttonMask.contains(.penTip), event.pressure == 0) {
            case (true, true):
                activeSource = nil
                lastSample = nil
                onSample?(.ended, sample)
            case (false, _), (_, false):
                lastSample = sample
                onSample?(.changed, sample)
        }
    }

    public override func tabletProximity(with event: NSEvent) {
        defer { super.tabletProximity(with: event) }
        guard let proximity = TabletProximity(event: event) else { return }
        let isAllowedDevice = proximityTracker.receive(proximity)
        if (!isAllowedDevice || !proximity.isEntering), activeSource == .tablet(deviceID: proximity.deviceID) {
            cancelActiveStroke()
        }
        onProximity?(proximity)
    }

    public override func mouseUp(with event: NSEvent) {
        guard event.type == .leftMouseUp,
            let source = capturedSource(for: event), source == activeSource
        else {
            super.mouseUp(with: event)
            return
        }
        let sample = TabletSample(event: event, in: self, source: source, lastSample: lastSample)
        activeSource = nil
        lastSample = nil
        onSample?(.ended, sample)
    }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveStroke()
        super.mouseCancelled(with: event)
    }

    public func cancelActiveStroke() {
        guard activeSource != nil else { return }
        activeSource = nil
        lastSample = nil
        onSample?(.cancelled, nil)
    }

    private func capturedSource(for event: NSEvent) -> TabletPointerSource? {
        guard let window = unsafe self.window else { return nil }
        switch event.type {
            case .tabletPoint:
                guard event.window == nil || event.window === window else { return nil }
            case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
                guard event.window === window else { return nil }
                switch event.subtype {
                    case .mouseEvent, .touch: return .primaryMouse
                    case .tabletPoint: break
                    default: return nil
                }
            default:
                return nil
        }
        let source = TabletPointerSource.tablet(deviceID: event.deviceID)
        return proximityTracker.isAllowed(source) ? source : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onTabletInput(
        isEnabled: Bool = true,
        onProximity: (@MainActor (TabletProximity) -> Void)? = nil,
        onSample: @escaping @MainActor (TabletSample.Phase, TabletSample?) -> Void,
    ) -> some View {
        overlay {
            TabletInputRepresentable(isEnabled: isEnabled, onProximity: onProximity, onSample: onSample)
                .accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct TabletInputRepresentable: NSViewRepresentable {
    let isEnabled: Bool
    let onProximity: (@MainActor (TabletProximity) -> Void)?
    let onSample: @MainActor (TabletSample.Phase, TabletSample?) -> Void

    func makeNSView(context: Context) -> TabletInputView {
        let view = TabletInputView()
        view.isTransparentToHitTesting = true
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: TabletInputView, context: Context) {
        view.isInputEnabled = isEnabled && context.environment.isEnabled
        view.onProximity = onProximity
        view.onSample = onSample
    }

    static func dismantleNSView(_ view: TabletInputView, coordinator _: Void) {
        view.cancelActiveStroke()
        view.onProximity = nil
        view.onSample = nil
    }
}
