public import CoreGraphics
internal import Darwin
internal import Encoding
internal import MacOSSPI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventSource {
    public enum ScrollPhase: Equatable, Sendable {
        case direct(CGScrollPhase)
        case momentum(CGMomentumScrollPhase)
        case cancelMomentum

        fileprivate var gesture: CGGesturePhase? {
            switch self {
            case .direct(let phase): CGGesturePhase(rawValue: phase.rawValue)
            case .momentum: nil
            case .cancelMomentum: .cancelled
            }
        }
    }

    public static let defaultPointsPerLine = 10.0

    public static func pointsPerLine(in state: CGEventSourceStateID = .combinedSessionState) -> Double { CGEventSource(stateID: state)?.pixelsPerLine.positive ?? defaultPointsPerLine }

    public static func synthetic(
        taggedWith userData: Int64 = 0, in state: CGEventSourceStateID = .privateState, pointsPerLine: Double? = nil, suppressingLocalEventsFor interval: Duration = .zero
    ) throws(PointerError) -> CGEventSource {
        let source = try PointerError.require(CGEventSource(stateID: state), or: .eventCreation)
        source.userData = userData
        source.localEventsSuppressionInterval = interval / .seconds(1)
        source.pixelsPerLine = pointsPerLine ?? source.pixelsPerLine
        return source
    }

    // --- [BUTTONS]

    public func mouseEvent(_ button: MouseButton, _ phase: MouseButton.Phase, at location: CGPoint, clickCount: Int64? = nil, flags: CGEventFlags? = nil) throws(PointerError) -> CGEvent {
        try Range.finite.check(Double(location.x), Double(location.y))
        let event = try PointerError.require(
            CGEvent(
                mouseEventSource: self, mouseType: button.eventType(for: phase), mouseCursorPosition: location,
                mouseButton: PointerError.require(button.cgMouseButton, or: .unrepresentable(Double(button.rawValue)))), or: .eventCreation)
        event.setIntegerValueField(.mouseEventClickState, value: clickCount ?? event.getIntegerValueField(.mouseEventClickState))
        event.flags = flags ?? event.flags
        return event
    }

    // --- [SCROLLING]

    public func scrollWheel(
        _ distance: SIMD2<Int64>, depth: Int64 = 0, unit: CGScrollEventUnit = .pixel, phase: ScrollPhase? = nil, at location: CGPoint? = nil, flags: CGEventFlags? = nil
    ) throws(PointerError) -> CGEvent {
        let (field, value): (CGEventField, UInt32) =
            switch phase {
            case .direct(let phase)?: (.scrollWheelEventScrollPhase, phase.rawValue)
            case .momentum(.none)?: throw .unsupportedDomain
            case .momentum(let phase)?: (.scrollWheelEventMomentumPhase, phase.rawValue)
            case .cancelMomentum?: (.scrollWheelEventMomentumPhase, CGMomentumScrollPhase.end.rawValue)
            case nil: (.scrollWheelEventMomentumPhase, CGMomentumScrollPhase.none.rawValue)
            }
        try Range.positive.check(pixelsPerLine)
        try Range.finite.check(location.map { Double($0.x) }, location.map { Double($0.y) })
        try PointerError.require(flags.map { $0.rawValue <= UInt32.max } != false, .unrepresentable(Double(flags?.rawValue ?? 0)))
        let event = try PointerError.require(CGEvent(scrollWheelEvent2Source: self, units: unit, wheelCount: UInt32(SIMD3<Int64>.scalarCount), wheel1: 0, wheel2: 0, wheel3: 0), or: .eventCreation)
        event.location = location ?? event.location
        event.flags = flags ?? event.flags
        let vector = SIMD3(distance.x, distance.y, depth)
        try WheelEvent.Axis.allCases.forEach { axis throws(PointerError) in try write(vector[axis.index], along: axis, in: unit, to: event) }
        event.setIntegerValueField(field, value: Int64(value))
        event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return event
    }

    private func write(_ distance: Int64, along axis: WheelEvent.Axis, in unit: CGScrollEventUnit, to event: CGEvent) throws(PointerError) {
        let scale = pixelsPerLine
        let (lines, points) = unit == .line ? (Double(distance), Double(distance) * scale) : (Double(distance) / scale, Double(distance))
        let line = try PointerError.require(Int16(exactly: lines.rounded(.towardZero)), or: .unrepresentable(lines))
        let fixed = try PointerError.require(lines.fixedPointWord, or: .unrepresentable(lines))
        let point = try PointerError.require(Int32(exactly: points.rounded()), or: .unrepresentable(points))
        try PointerError.require(Float(exactly: points) != nil, .unrepresentable(points))
        axis.hid.write(to: event, line: line, fixed: fixed, point: point, raw: points, accelerated: points)
    }

    public func postScroll(
        _ distance: SIMD2<Int64>, depth: Int64 = 0, unit: CGScrollEventUnit = .pixel, phase: ScrollPhase? = nil, at location: CGPoint? = nil, flags: CGEventFlags? = nil, withGesture: Bool = true,
        deliveringTo post: (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }
    ) throws(PointerError) {
        let wheel = try scrollWheel(distance, depth: depth, unit: unit, phase: phase, at: location, flags: flags)
        switch withGesture ? phase?.gesture : nil {
        case nil: post(wheel)
        case let phase?:
            let gesture = try PointerError.require(CGEvent(source: self), or: .eventCreation)
            gesture.type = .gesture
            (gesture.location, gesture.flags, gesture.timestamp) = (wheel.location, wheel.flags, wheel.timestamp)
            gesture.setIntegerValueField(.gestureHIDType, value: kIOHIDEventTypeScroll)
            gesture.setIntegerValueField(.gesturePhase, value: Int64(phase.rawValue))
            gesture.setDoubleValueField(.gestureScrollX, value: wheel.getDoubleValueField(.scrollWheelEventPointDeltaAxis2))
            gesture.setDoubleValueField(.gestureScrollY, value: wheel.getDoubleValueField(.scrollWheelEventPointDeltaAxis1))
            post(gesture)
            post(wheel)
        }
    }
}

extension Double { fileprivate var positive: Self? { Range.positive.contains(self) ? self : nil } }
