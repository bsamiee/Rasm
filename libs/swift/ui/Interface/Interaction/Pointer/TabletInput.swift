public import AppKit
public import CoreGraphics
internal import Desktop
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum TabletPointerSource: Hashable, Sendable {
    case primaryMouse
    case forceTouch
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

    public var isInkingCapable: Bool { self != .cursor }
    public static let inkingDevices = Set(allCases.filter(\.isInkingCapable))
}

// --- [MODELS] --------------------------------------------------------------------------

public struct TabletProximity: Equatable, Sendable {
    // --- [TOOL]

    public struct Tool: Equatable, Sendable {
        public let deviceType: TabletPointingDevice
        public let capabilityMask: Int
        public let uniqueID: UInt64?
        public let pointingDeviceID: Int?
        public let systemTabletID: Int?

        public init(deviceType: TabletPointingDevice, capabilityMask: Int = 0, uniqueID: UInt64? = nil, pointingDeviceID: Int? = nil, systemTabletID: Int? = nil) {
            self.deviceType = deviceType
            self.capabilityMask = capabilityMask
            self.uniqueID = uniqueID
            self.pointingDeviceID = pointingDeviceID
            self.systemTabletID = systemTabletID
        }

        fileprivate func matches(_ other: Self) -> Bool {
            (deviceType == other.deviceType || deviceType == .unknown || other.deviceType == .unknown) && (uniqueID == other.uniqueID || uniqueID == nil || other.uniqueID == nil)
                && (pointingDeviceID == other.pointingDeviceID || pointingDeviceID == nil || other.pointingDeviceID == nil)
                && (systemTabletID == other.systemTabletID || systemTabletID == nil || other.systemTabletID == nil)
        }
    }

    // --- [OBSERVATION]

    public let deviceID: Int
    public let isEntering: Bool
    public let tool: Tool
    public let timestamp: TimeInterval

    public init(deviceID: Int, isEntering: Bool, tool: Tool, timestamp: TimeInterval = 0) {
        self.deviceID = deviceID
        self.isEntering = isEntering
        self.tool = tool
        self.timestamp = timestamp
    }

    public init?(event: NSEvent) {
        switch event.pointerSubtype {
        case .tabletProximity:
            self.init(
                deviceID: event.deviceID, isEntering: event.isEnteringProximity,
                tool: Tool(
                    deviceType: TabletPointingDevice(event.pointingDeviceType), capabilityMask: event.capabilityMask, uniqueID: event.uniqueID == 0 ? nil : event.uniqueID,
                    pointingDeviceID: event.pointingDeviceID, systemTabletID: event.systemTabletID), timestamp: event.timestamp)
        default: return nil
        }
    }
}

public struct TabletProximityTracker: Equatable, Sendable {
    public var acceptedDevices: Set<TabletPointingDevice>
    fileprivate private(set) var observations: [Int: TabletProximity] = [:]

    public init(acceptedDevices: Set<TabletPointingDevice> = TabletPointingDevice.inkingDevices) { self.acceptedDevices = acceptedDevices }

    public func deviceType(for source: TabletPointerSource) -> TabletPointingDevice {
        switch source {
        case .primaryMouse, .forceTouch: .unknown
        case .tablet(let deviceID): observations[deviceID].flatMap { $0.isEntering ? $0.tool.deviceType : nil } ?? .unknown
        }
    }

    public func isAllowed(_ source: TabletPointerSource) -> Bool {
        switch source {
        case .primaryMouse, .forceTouch: true
        case .tablet: acceptedDevices.contains(deviceType(for: source))
        }
    }

    @discardableResult public mutating func receive(_ proximity: TabletProximity) -> Bool {
        switch observations[proximity.deviceID] {
        case _ where !proximity.timestamp.isFinite || proximity.timestamp < 0: return false
        case let current? where current.timestamp > proximity.timestamp || (!proximity.isEntering && current.isEntering && !current.tool.matches(proximity.tool)): break
        default: observations[proximity.deviceID] = proximity
        }
        return !proximity.isEntering || acceptedDevices.contains(proximity.tool.deviceType)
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
    public let tool: TabletProximity.Tool?
    public let location: CGPoint
    public let timestamp: TimeInterval
    public let pressure: CGFloat
    public let tilt: CGPoint
    public let azimuth: CGFloat?
    public let altitude: CGFloat
    public let rotation: CGFloat
    public let tangentialPressure: CGFloat
    public let tabletPosition: SIMD3<Int>?
    public let penButtons: NSEvent.ButtonMask

    public var deviceType: TabletPointingDevice { tool?.deviceType ?? .unknown }

    public init?(
        source: TabletPointerSource, location: CGPoint, timestamp: TimeInterval, tool: TabletProximity.Tool? = nil, pressure: CGFloat = 1, tilt: CGPoint = .zero, azimuthVector: CGPoint = .zero,
        rotation: CGFloat = 0, tangentialPressure: CGFloat = 0, tabletPosition: SIMD3<Int>? = nil, penButtons: NSEvent.ButtonMask = []
    ) {
        let isValid = location.isFinite && timestamp.isFinite && timestamp >= 0 && pressure.isFinite && tilt.isFinite && azimuthVector.isFinite && rotation.isFinite && tangentialPressure.isFinite
        self.source = source
        self.location = location
        self.timestamp = timestamp
        self.pressure = source == .primaryMouse ? 1 : min(max(pressure, 0), 1)
        switch isValid ? source : nil {
        case nil: return nil
        case .some(.primaryMouse), .some(.forceTouch):
            self.tool = nil
            self.tilt = .zero
            azimuth = nil
            altitude = .pi / 2
            self.rotation = 0
            self.tangentialPressure = 0
            self.tabletPosition = nil
            self.penButtons = []
        case .some(.tablet):
            self.tool = tool
            self.tilt = tilt
            let angle = azimuthVector == .zero ? nil : atan2(azimuthVector.y, azimuthVector.x)
            azimuth = angle.map { $0 < 0 ? $0 + 2 * .pi : $0 }
            altitude = (1 - min(1, hypot(tilt.x, tilt.y))) * .pi / 2
            self.rotation = rotation
            self.tangentialPressure = min(max(tangentialPressure, -1), 1)
            self.tabletPosition = tabletPosition
            self.penButtons = penButtons
        }
    }

    // --- [APPKIT]

    @MainActor public init?(event: NSEvent, in view: NSView, source: TabletPointerSource, tool: TabletProximity.Tool? = nil, lastSample: Self? = nil) {
        switch (source, event.type, event.pointerSubtype) {
        case (.primaryMouse, .mouseMoved, .mouseEvent), (.primaryMouse, .leftMouseDown, .mouseEvent), (.primaryMouse, .leftMouseDragged, .mouseEvent), (.primaryMouse, .leftMouseUp, .mouseEvent),
            (.primaryMouse, .leftMouseDragged, .touch), (.primaryMouse, .leftMouseUp, .touch):
            self.init(source: source, location: view.convert(event.locationInWindow, from: nil), timestamp: event.timestamp)
        case (.forceTouch, .leftMouseDown, .mouseEvent), (.forceTouch, .leftMouseDragged, .mouseEvent), (.forceTouch, .leftMouseUp, .mouseEvent), (.forceTouch, .leftMouseDown, .touch),
            (.forceTouch, .leftMouseDragged, .touch), (.forceTouch, .leftMouseUp, .touch):
            self.init(source: source, location: view.convert(event.locationInWindow, from: nil), timestamp: event.timestamp, pressure: CGFloat(event.pressure))
        case (.forceTouch, .pressure, _) where event.stage == 1:
            switch lastSample {
            case let sample? where sample.source == .forceTouch && event.timestamp >= sample.timestamp:
                self.init(source: source, location: sample.location, timestamp: event.timestamp, pressure: CGFloat(event.pressure))
            default: return nil
            }
        case (.tablet(let device), _, .tabletPoint) where device == event.deviceID:
            let position = SIMD3(event.absoluteX, event.absoluteY, event.absoluteZ)
            let location: CGPoint? =
                switch (unsafe view.window, event.type, event.window) {
                case (let window?, .tabletPoint, _):
                    event.cgEvent.map(\.unflippedLocation).flatMap { $0.isFinite ? view.convert(window.convertPoint(fromScreen: $0), from: nil) : nil }
                        ?? lastSample.flatMap { sample in
                            sample.source == source && sample.tool == tool && sample.tabletPosition?.x == position.x && sample.tabletPosition?.y == position.y ? sample.location : nil
                        }
                case (let window?, _, nil): view.convert(window.convertPoint(fromScreen: event.locationInWindow), from: nil)
                case (let window?, _, let origin?) where window === origin: view.convert(event.locationInWindow, from: nil)
                default: nil
                }
            let tilt = event.tilt
            let origin = view.convert(CGPoint.zero, from: nil)
            let tip = view.convert(CGPoint(x: tilt.x, y: -tilt.y), from: nil)
            switch location {
            case let location?:
                self.init(
                    source: source, location: location, timestamp: event.timestamp, tool: tool, pressure: event.tabletPressure, tilt: tilt,
                    azimuthVector: CGPoint(x: tip.x - origin.x, y: tip.y - origin.y), rotation: CGFloat(event.rotation), tangentialPressure: CGFloat(event.tangentialPressure),
                    tabletPosition: position, penButtons: event.buttonMask)
            case nil: return nil
            }
        default: return nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class TabletInputView: NSView {
    // --- [STATE]

    private enum Delivery { case observed, handled }
    private enum Ingress { case monitor, responder }

    public var isInputEnabled = true { didSet { reconcileInput() } }
    public var isTransparentToHitTesting = false {
        didSet {
            switch lastSample {
            case .some where oldValue != isTransparentToHitTesting: cancelActiveStroke()
            default: break
            }
        }
    }

    public var acceptedDevices: Set<TabletPointingDevice> {
        get { proximityTracker.acceptedDevices }
        set {
            proximityTracker.acceptedDevices = newValue
            reconcileInput()
        }
    }

    public var onSample: (@MainActor (TabletSample.Phase, TabletSample?) -> Void)?
    public var onProximity: (@MainActor (TabletProximity) -> Void)?
    public var onHover: (@MainActor (TabletSample) -> Void)? { didSet { updateTrackingAreas() } }

    private var proximityTracker = TabletProximityTracker()
    private var tabletContacts: [Int: (timestamp: TimeInterval, isContacting: Bool)] = [:]
    private var lastSample: TabletSample?
    private var routedTabletEvent: (event: NSEvent, delivery: Delivery)?
    private var observation: WindowObservation?
    private var monitor: EventMonitor?
    private var hoverArea: NSTrackingArea?
    private var mouseMoves: MouseMoveDelivery?

    isolated deinit {
        observation = nil
        monitor = nil
        mouseMoves = nil
    }

    // --- [GEOMETRY]

    public override var isFlipped: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? { isInputEnabled && !isTransparentToHitTesting ? super.hitTest(point) : nil }

    private func containsInput(at point: CGPoint, in window: NSWindow) -> Bool {
        switch (visibleRect.contains(point), isTransparentToHitTesting) {
        case (false, _): return false
        case (true, true): return true
        case (true, false):
            let location = convert(point, to: nil)
            let hit = window.contentView.flatMap { content in content.hitTest((unsafe content.superview)?.convert(location, from: nil) ?? location) }
            return hit === self || hit?.isDescendant(of: self) == true
        }
    }

    // --- [LIFECYCLE]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch newWindow !== (unsafe window) {
        case true:
            teardownWatches()
            resetProximity()
        case false: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pressureConfiguration = pressureConfiguration ?? NSPressureConfiguration(pressureBehavior: .primaryGeneric)
        reconcileWatches()
    }

    public override func viewDidHide() {
        cancelActiveStroke()
        super.viewDidHide()
        reconcileWatches()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        reconcileWatches()
    }

    private func teardownWatches() {
        observation = nil
        monitor = nil
        routedTabletEvent = nil
        switch hoverArea.take() {
        case let area?: removeTrackingArea(area)
        case nil: break
        }
        mouseMoves = nil
    }

    private func reconcileWatches() {
        switch (isInputEnabled && !isHiddenOrHasHiddenAncestor, unsafe window) {
        case (true, let host?):
            observation =
                observation
                ?? WindowObservation(
                    for: host,
                    onInterruption: { [weak self] interruption in
                        switch interruption {
                        case .application: self?.resetProximity()
                        case .window, .visibility, .display: self?.cancelActiveStroke()
                        }
                    })
            monitor =
                monitor
                ?? EventMonitor.local(matching: [
                    .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp, .otherMouseDown, .otherMouseDragged, .otherMouseUp,
                    .mouseCancelled, .pressure, .tabletPoint, .tabletProximity
                ]) { [weak self, weak host] event in
                    switch (self, host) {
                    case (let view?, let host?): view.route(event, in: host)
                    default: break
                    }
                    return event
                }
            updateTrackingAreas()
        default: teardownWatches()
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        switch (isInputEnabled && !isHiddenOrHasHiddenAncestor, onHover, unsafe window, hoverArea) {
        case (true, .some, let window?, nil):
            mouseMoves = MouseMoveDelivery.acquire(for: window)
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        case (true, .some, let window?, .some): mouseMoves = mouseMoves ?? MouseMoveDelivery.acquire(for: window)
        default:
            switch hoverArea.take() {
            case let area?: removeTrackingArea(area)
            case nil: break
            }
            mouseMoves = nil
        }
    }

    private func reconcileInput() {
        reconcileWatches()
        switch (isInputEnabled, lastSample) {
        case (false, _): cancelActiveStroke()
        case (true, let sample?) where !proximityTracker.isAllowed(sample.source): cancelActiveStroke()
        default: break
        }
    }

    private func resetProximity() {
        proximityTracker = TabletProximityTracker(acceptedDevices: acceptedDevices)
        tabletContacts.removeAll()
        cancelActiveStroke()
    }

    // --- [ROUTING]

    private func route(_ event: NSEvent, in window: NSWindow) {
        switch (event.pointerSubtype, event.type) {
        case (.tabletProximity, _):
            switch TabletProximity(event: event) {
            case let proximity?: receiveProximity(proximity, report: window === (event.window ?? NSApp.keyWindow))
            case nil: break
            }
        case (.tabletPoint, _): routedTabletEvent = (event, receiveTabletPoint(event, in: window))
        case (_, .mouseCancelled) where event.window === window: cancelActiveStroke()
        case (.mouseEvent, _), (.touch, _), (nil, .pressure): _ = receiveMouse(event, via: .monitor)
        default: break
        }
    }

    private func consumeTabletPoint(_ event: NSEvent) -> Delivery {
        switch (routedTabletEvent, unsafe window) {
        case (let routed?, _) where routed.event === event: return routed.delivery
        case (_, let window?) where !isTransparentToHitTesting: return receiveTabletPoint(event, in: window)
        default: return .observed
        }
    }

    public override func mouseDown(with event: NSEvent) { dispatch(event, otherwise: super.mouseDown(with:)) }
    public override func mouseDragged(with event: NSEvent) { dispatch(event, otherwise: super.mouseDragged(with:)) }
    public override func mouseUp(with event: NSEvent) { dispatch(event, otherwise: super.mouseUp(with:)) }
    public override func rightMouseDown(with event: NSEvent) { dispatch(event, otherwise: super.rightMouseDown(with:)) }
    public override func rightMouseDragged(with event: NSEvent) { dispatch(event, otherwise: super.rightMouseDragged(with:)) }
    public override func rightMouseUp(with event: NSEvent) { dispatch(event, otherwise: super.rightMouseUp(with:)) }
    public override func otherMouseDown(with event: NSEvent) { dispatch(event, otherwise: super.otherMouseDown(with:)) }
    public override func otherMouseDragged(with event: NSEvent) { dispatch(event, otherwise: super.otherMouseDragged(with:)) }
    public override func otherMouseUp(with event: NSEvent) { dispatch(event, otherwise: super.otherMouseUp(with:)) }
    public override func tabletPoint(with event: NSEvent) { dispatch(event, otherwise: super.tabletPoint(with:)) }
    public override func pressureChange(with event: NSEvent) { dispatch(event, otherwise: super.pressureChange(with:)) }

    private func dispatch(_ event: NSEvent, otherwise forward: (NSEvent) -> Void) {
        switch event.pointerSubtype == .tabletPoint ? consumeTabletPoint(event) : receiveMouse(event, via: .responder) {
        case .handled: break
        case .observed: forward(event)
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        switch event.pointerSubtype {
        case .tabletPoint: _ = consumeTabletPoint(event)
        default: break
        }
        super.mouseMoved(with: event)
    }

    public override func tabletProximity(with event: NSEvent) {
        switch TabletProximity(event: event) {
        case let proximity?: receiveProximity(proximity, report: true)
        case nil: break
        }
        super.tabletProximity(with: event)
    }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveStroke()
        super.mouseCancelled(with: event)
    }

    public func cancelActiveStroke() {
        switch lastSample.take() {
        case .some: onSample?(.cancelled, nil)
        case nil: break
        }
    }

    // --- [MOUSE]

    private func receiveMouse(_ event: NSEvent, via ingress: Ingress) -> Delivery {
        switch unsafe window {
        case let window? where (ingress == .responder || isTransparentToHitTesting) && isInputEnabled && !isHiddenOrHasHiddenAncestor && event.window === window:
            let previous = lastSample
            let source: TabletPointerSource
            switch (event.pointerSubtype, event.type) {
            case (.mouseEvent, .leftMouseDown): source = event.associatedEventsMask.contains(.pressure) ? .forceTouch : .primaryMouse
            case (.touch, .leftMouseDown): source = .forceTouch
            case (.mouseEvent, .leftMouseDragged), (.mouseEvent, .leftMouseUp), (.touch, .leftMouseDragged), (.touch, .leftMouseUp):
                source = previous?.source == .forceTouch ? .forceTouch : .primaryMouse
            case (_, .pressure) where event.stage == 1 && previous?.source == .forceTouch: source = .forceTouch
            default: return .observed
            }
            let sample = TabletSample(event: event, in: self, source: source, lastSample: previous)
            switch (event.type, previous, sample) {
            case (.leftMouseDown, nil, let sample?) where onSample != nil && visibleRect.contains(sample.location) && (!isTransparentToHitTesting || window.isKeyWindow):
                lastSample = sample
                onSample?(.began, sample)
            case (.leftMouseUp, let previous?, _) where source == previous.source && event.timestamp >= previous.timestamp:
                lastSample = nil
                onSample?(.ended, sample)
            case (.leftMouseDragged, let previous?, _) where source == previous.source && event.timestamp >= previous.timestamp,
                (.pressure, let previous?, _) where event.timestamp >= previous.timestamp:
                switch sample {
                case let updated?: updateStroke(from: previous, to: updated)
                case nil: break
                }
            default: return .observed
            }
            return .handled
        default: return .observed
        }
    }

    // --- [TABLET]

    private func receiveProximity(_ proximity: TabletProximity, report: Bool) {
        let previous = proximityTracker.observations[proximity.deviceID]
        let allowed = proximityTracker.receive(proximity)
        let current = proximityTracker.observations[proximity.deviceID]
        switch current {
        case let observation? where observation == proximity && observation != previous:
            switch previous {
            case let prior? where observation.isEntering && allowed && prior.tool.deviceType == observation.tool.deviceType && prior.tool.matches(observation.tool): break
            default:
                tabletContacts.removeValue(forKey: observation.deviceID)
                switch lastSample?.source {
                case .tablet(let device) where device == observation.deviceID: cancelActiveStroke()
                default: break
                }
            }
            (report ? onProximity : nil)?(observation)
        default: break
        }
    }

    private func receiveTabletPoint(_ event: NSEvent, in window: NSWindow) -> Delivery {
        let device = event.deviceID
        let source = TabletPointerSource.tablet(deviceID: device)
        let observation = proximityTracker.observations[device]
        let contact = tabletContacts[device]
        let previous = lastSample
        switch observation {
        case let prior? where !prior.isEntering || event.timestamp < prior.timestamp: return .observed
        case _ where !event.timestamp.isFinite || event.timestamp < (contact?.timestamp ?? 0): return .observed
        default: break
        }
        let tool = observation?.tool
        let buttons = event.buttonMask
        let isContacting =
            switch (event.type, buttons) {
            case (.leftMouseUp, _): false
            case (_, let buttons) where buttons.contains(.penTip): true
            case (_, let buttons) where !buttons.isDisjoint(with: [.penLowerSide, .penUpperSide]): false
            case (.leftMouseDown, _), (.leftMouseDragged, _): tool?.deviceType == .eraser || tool?.deviceType == .cursor || event.tabletPressure > 0
            default: event.tabletPressure > 0
            }
        tabletContacts[device] = (event.timestamp, isContacting)
        let belongsHere = window === (event.window ?? NSApp.keyWindow)
        let delivery: Delivery = belongsHere && !isTransparentToHitTesting ? .handled : .observed
        let sample = belongsHere ? TabletSample(event: event, in: self, source: source, tool: tool, lastSample: previous) : nil
        switch (isInputEnabled && !isHiddenOrHasHiddenAncestor && proximityTracker.isAllowed(source), previous, isContacting, sample) {
        case (true, nil, true, let sample?) where contact?.isContacting != true && onSample != nil && window.isKeyWindow && containsInput(at: sample.location, in: window):
            lastSample = sample
            onSample?(.began, sample)
            return delivery
        case (true, let previous?, false, _) where previous.source == source && event.timestamp >= previous.timestamp:
            lastSample = nil
            onSample?(.ended, sample)
            return delivery
        case (true, let previous?, true, _) where previous.source == source && event.timestamp >= previous.timestamp:
            switch sample {
            case let updated?: updateStroke(from: previous, to: updated)
            case nil: break
            }
            return delivery
        case (true, _, false, let sample?) where onHover != nil && containsInput(at: sample.location, in: window):
            onHover?(sample)
            return .observed
        default: return .observed
        }
    }

    private func updateStroke(from previous: TabletSample, to sample: TabletSample) {
        switch sample == previous ? nil : sample {
        case let updated?:
            lastSample = updated
            onSample?(.changed, updated)
        case nil: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSEvent {
    fileprivate var pointerSubtype: EventSubtype? {
        switch type {
        case .tabletPoint: .tabletPoint
        case .tabletProximity: .tabletProximity
        case .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp, .otherMouseDown, .otherMouseDragged, .otherMouseUp: subtype
        default: nil
        }
    }

    fileprivate var tabletPressure: CGFloat { type == .mouseMoved ? 0 : CGFloat(pressure) }
}

extension View {
    public func onTabletInput(
        isEnabled: Bool = true, acceptedDevices: Set<TabletPointingDevice> = TabletPointingDevice.inkingDevices, onProximity: (@MainActor (TabletProximity) -> Void)? = nil,
        onHover: (@MainActor (TabletSample) -> Void)? = nil, onSample: @escaping @MainActor (TabletSample.Phase, TabletSample?) -> Void
    ) -> some View {
        overlay { TabletInputRepresentable(isEnabled: isEnabled, acceptedDevices: acceptedDevices, onProximity: onProximity, onHover: onHover, onSample: onSample).accessibilityHidden(true) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct TabletInputRepresentable: NSViewRepresentable {
    let isEnabled: Bool
    let acceptedDevices: Set<TabletPointingDevice>
    let onProximity: (@MainActor (TabletProximity) -> Void)?
    let onHover: (@MainActor (TabletSample) -> Void)?
    let onSample: @MainActor (TabletSample.Phase, TabletSample?) -> Void

    @Environment(\.suppressesPointerHover) private var isSuppressed

    func makeNSView(context: Context) -> TabletInputView {
        let view = TabletInputView()
        view.isTransparentToHitTesting = true
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: TabletInputView, context: Context) {
        view.isInputEnabled = isEnabled && context.environment.isEnabled && !isSuppressed
        view.acceptedDevices = acceptedDevices
        view.onProximity = onProximity
        view.onHover = onHover
        view.onSample = onSample
    }

    static func dismantleNSView(_ view: TabletInputView, coordinator _: Void) {
        view.isInputEnabled = false
        view.onProximity = nil
        view.onHover = nil
        view.onSample = nil
    }
}
