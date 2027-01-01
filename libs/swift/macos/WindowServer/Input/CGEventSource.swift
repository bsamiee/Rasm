public import CoreGraphics
internal import Desktop
internal import Dispatch
internal import Encoding
internal import MacOSSPI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventSource {
    public enum ScrollPhase: Equatable, Sendable {
        case direct(CGScrollPhase)
        case momentum(CGMomentumScrollPhase)
        case cancelMomentum
    }

    package func scrollWheel(_ points: SIMD2<Int64>, phase: ScrollPhase, at location: CGPoint?, flags: CGEventFlags?) throws(WindowServerError) -> CGEvent {
        let (field, value): (CGEventField, UInt32) =
            switch phase {
            case .direct(let phase): (.scrollWheelEventScrollPhase, phase.rawValue)
            case .momentum(.none): throw .init(CGError.illegalArgument)
            case .momentum(let phase): (.scrollWheelEventMomentumPhase, phase.rawValue)
            case .cancelMomentum: (.scrollWheelEventMomentumPhase, CGMomentumScrollPhase.end.rawValue)
            }
        let scale = pixelsPerLine
        try WindowServerError.require(scale.isFinite && scale > 0, .init(CGError.illegalArgument))
        let wheel = try WindowServerError.require(
            CGEvent(scrollWheelEvent2Source: self, units: .pixel, wheelCount: UInt32(SIMD2<Int64>.scalarCount), wheel1: 0, wheel2: 0, wheel3: 0), or: .init(CGError.failure))
        switch location {
        case let point? where point.isFinite: wheel.location = point
        case .some: throw .init(CGError.illegalArgument)
        case nil: break
        }
        switch flags {
        case let modifiers? where modifiers.rawValue <= UInt32.max: wheel.flags = modifiers
        case .some: throw .init(CGError.rangeCheck)
        case nil: break
        }

        let range = Double(Int16.min)...Double(sign: .plus, exponent: -Int16.bitWidth, significand: Double(Int32.max))
        func write(_ delta: Int64, line: CGEventField, fixed: CGEventField, point: CGEventField, raw: CGEventField, accelerated: CGEventField) throws(WindowServerError) {
            let pixels = Double(delta)
            let lines = pixels / scale
            try WindowServerError.require(Int32(exactly: delta) != nil && Float(exactly: delta) != nil && range.contains(lines), .init(CGError.rangeCheck))
            wheel.setIntegerValueField(line, value: Int64(lines))
            wheel.setDoubleValueField(fixed, value: lines)
            wheel.setIntegerValueField(point, value: delta)
            wheel.setDoubleValueField(raw, value: pixels)
            wheel.setDoubleValueField(accelerated, value: pixels)
        }
        try write(
            points.y, line: .scrollWheelEventDeltaAxis1, fixed: .scrollWheelEventFixedPtDeltaAxis1, point: .scrollWheelEventPointDeltaAxis1, raw: .scrollWheelEventRawDeltaAxis1,
            accelerated: .scrollWheelEventAcceleratedDeltaAxis1)
        try write(
            points.x, line: .scrollWheelEventDeltaAxis2, fixed: .scrollWheelEventFixedPtDeltaAxis2, point: .scrollWheelEventPointDeltaAxis2, raw: .scrollWheelEventRawDeltaAxis2,
            accelerated: .scrollWheelEventAcceleratedDeltaAxis2)
        wheel.setIntegerValueField(field, value: Int64(value))
        wheel.timestamp = DispatchTime.now().uptimeNanoseconds
        return wheel
    }

    public func postScroll(
        _ points: SIMD2<Int64>, phase: ScrollPhase, at location: CGPoint? = nil, flags: CGEventFlags? = nil, withGesture: Bool = true,
        deliveringTo post: (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }
    ) throws(WindowServerError) {
        let wheel = try scrollWheel(points, phase: phase, at: location, flags: flags)
        let gesture: CGGesturePhase? =
            switch phase {
            case .direct(let phase): CGGesturePhase(rawValue: phase.rawValue)
            case .momentum: nil
            case .cancelMomentum: .cancelled
            }
        switch gesture {
        case let phase? where withGesture:
            let companion = try WindowServerError.require(CGEvent(source: self), or: .init(CGError.failure))
            companion.type = .gesture
            companion.location = wheel.location
            companion.flags = wheel.flags
            companion.timestamp = wheel.timestamp
            companion.setIntegerValueField(.gestureHIDType, value: kIOHIDEventTypeScroll)
            companion.setIntegerValueField(.gesturePhase, value: Int64(phase.rawValue))
            companion.setDoubleValueField(.gestureScrollX, value: Double(points.x))
            companion.setDoubleValueField(.gestureScrollY, value: Double(points.y))
            post(companion)
        default: break
        }
        post(wheel)
    }
}
