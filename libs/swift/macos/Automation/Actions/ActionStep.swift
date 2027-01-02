public import AccessibilityControl
public import AppKit
public import CasePaths
public import Containers
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
public import Interface
public import Keyboard
internal import MemberwiseInit
internal import OrderedCollections
public import Pointer
public import SwiftUI
public import WindowServer
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct ActionPolicy: Sendable {
    public enum Observation: String, Codable, Sendable {
        case diagnostics
        case files
        case foreground
        case pixels
        case pasteboard
        case pasteboardText
    }

    public enum Batch: String, Codable, Sendable {
        case sequential
        case independent
    }

    @MemberwiseInit(.public) public struct InputTiming: Equatable, Sendable {
        public static let standard = Self()

        public var replyLimit: Duration = .seconds(120)
        public var clicksPerInterval = 4
        public var maximumCadence: Duration = .milliseconds(80)
        public var textStrokeSpacing: Duration = .milliseconds(1)
        public var dragStepPoints: Double = 24
        public var dragStepRange: ClosedRange<Int> = 3...12
        public var dragCurve: UnitCurve = .easeInOut
        public var settle: Duration = .milliseconds(250)
    }

    public var selectAllShortcut: KeyChord = KeyChord(.character("a"), [.command])
    public var confirmShortcut: KeyChord = KeyChord(.special(.return))
    public var stepLimit = 256
    public var rowSearchBudget = 256
    public var menuDepth = 64
    public var hostDepth = 16
    public var windowFrameTolerance: CGFloat = 4
    public var frameWrite: FrameWritePolicy = .init(tolerance: CGRect(x: 1, y: 1, width: 1, height: 1))
    public var edgeHiding: EdgeHidePolicy = .init()
    public var resizeMargin: CGFloat = 4
    public var observations: Set<Observation> = []
    public var through: InputRoute.Kind?
    public var batch: Batch = .sequential
    public var inputTiming: InputTiming = .standard
}

public struct ActionStep: Decodable, Sendable, CustomStringConvertible {
    let action: Action
    let target: ElementReference?
    public let from: InputRoute.Kind?

    init(_ action: Action, on target: ElementReference? = nil, from: InputRoute.Kind? = nil) { (self.action, self.target, self.from) = (action, target, from) }

    public var element: ElementReference? { target ?? action[case: \.input]?.0.path.first?.element }

    public var description: String {
        switch action {
        case .arrange: "arrange window\(target?.control.map { ref in " at ref \(ref)" } ?? "")"
        case .press(let action): action.rawValue
        case .set(let value): "set \(value)"
        case .copy(let content): "copy \(content)"
        case .select(let range): "select \(range)"
        case .replace(let range, let text): "replace \(range) with \(text.debugDescription)"
        case .input(let input, _): input.description
        }
    }
}

extension ActionStep {

    // --- [ACTION_TARGETS]

    @CasePathable enum Action: Sendable {
        case arrange(WindowLayoutAction, motion: FrameMotion)
        case press(NSAccessibility.Action)
        case set(AttributeScalar)
        case copy(Pasteboard.Content)
        case select(TextRange)
        case replace(TextRange, with: String)
        case input(Input<PointerTarget>, windows: [CGWindowID] = [])
    }

    public enum TextRange: Decodable, Hashable, Sendable, CustomStringConvertible {
        case characters(Range<Int>)
        case text(String)

        public init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            self =
                switch try value.decodeIfMatching(String.self) {
                case let text?: .text(text)
                case nil:
                    switch try value.decode(AccessibilityControl.TextRange.self) {
                    case let span where span.location >= 0 && (0...Int.max - span.location).contains(span.length): .characters(span.location..<span.location + span.length)
                    case let span: throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(span) is not text or {location, length} within \(Int.max)")
                    }
                }
        }

        public var description: String {
            switch self {
            case .characters(let span) where span.lowerBound >= 0: "\(span.lowerBound)+\(span.count)"
            case .characters(let span): "\(span.lowerBound)..<\(span.upperBound)"
            case .text(let text): text.debugDescription
            }
        }
    }

    // --- [POINTER_INPUT]

    public enum Edge: String, CaseIterable, Decodable, Hashable, Sendable {
        case down
        case up
    }

    @MemberwiseInit(.public) public struct Sample: Decodable, Hashable, Sendable, CustomStringConvertible {
        private enum CodingKeys: CodingKey { case at, pressure, tilt, rotation, tangentialPressure, absoluteZ }

        public let at: SIMD2<Double>
        public var pressure: Double? = nil
        public var tilt: SIMD2<Double>? = nil
        public var rotation: Double? = nil
        public var tangentialPressure: Double? = nil
        public var absoluteZ: Double? = nil

        public init(from decoder: any Decoder) throws(any Error) {
            switch try decoder.singleValueContainer().decodeIfMatching([Double].self) {
            case let numbers? where [2, 3, 5].contains(numbers.count):
                self.init(at: SIMD2(numbers[0], numbers[1]), pressure: numbers.dropFirst(2).first, tilt: numbers.dropFirst(3).first.map { SIMD2($0, numbers[4]) })
            case let numbers?: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(numbers) is not [x, y, pressure?, tiltX?, tiltY?]"))
            case nil:
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                try self.init(
                    at: fields.decode(SIMD2<Double>.self, forKey: .at), pressure: fields.decodeIfPresent(Double.self, forKey: .pressure),
                    tilt: fields.decodeIfPresent(SIMD2<Double>.self, forKey: .tilt), rotation: fields.decodeIfPresent(Double.self, forKey: .rotation),
                    tangentialPressure: fields.decodeIfPresent(Double.self, forKey: .tangentialPressure), absoluteZ: fields.decodeIfPresent(Double.self, forKey: .absoluteZ))
            }
        }

        var usesPen: Bool { pressure != nil || tilt != nil || rotation != nil || tangentialPressure != nil || absoluteZ != nil }
        var point: CGPoint { CGPoint(x: at.x, y: at.y) }

        fileprivate var isWithinPenRange: Bool {
            (0...1).contains(pressure ?? 0) && [tilt?.x, tilt?.y, tangentialPressure].allSatisfy { (-1...1).contains($0 ?? 0) } && (rotation ?? 0).isFinite
                && Int32(exactly: (absoluteZ ?? 0).rounded()) != nil
        }

        public var description: String { at.coordinates }

        static func center(of frame: CGRect?, preferring activation: CGPoint?) -> Self? {
            switch (frame, activation) {
            case (let frame?, let point?) where frame.isFiniteNonEmpty && frame.contains(point) && Float(point.x).isFinite && Float(point.y).isFinite: Self(at: SIMD2(point.x, point.y))
            case (let frame?, _) where frame.isFiniteNonEmpty && Float(frame.midX).isFinite && Float(frame.midY).isFinite: Self(at: SIMD2(frame.midX, frame.midY))
            case (.some, _), (nil, _): nil
            }
        }

        func touching(at pressure: Double) -> Self {
            Self(at: at, pressure: self.pressure ?? pressure, tilt: tilt ?? .zero, rotation: rotation, tangentialPressure: tangentialPressure, absoluteZ: absoluteZ)
        }

        func mixed(with other: Self, by fraction: Double) -> Self {
            func mix(_ field: KeyPath<Self, Double?>) -> Double? { self[keyPath: field].flatMap { start in other[keyPath: field].map { end in simd_mix(start, end, fraction) } } }
            let weight = SIMD2(repeating: fraction)
            return Self(
                at: simd_mix(at, other.at, weight), pressure: mix(\.pressure), tilt: tilt.flatMap { start in other.tilt.map { end in simd_mix(start, end, weight) } }, rotation: mix(\.rotation),
                tangentialPressure: mix(\.tangentialPressure), absoluteZ: mix(\.absoluteZ))
        }
    }

    @MemberwiseInit(.public) @DefaultedCodable public struct Stylus: Hashable, Sendable {
        public enum PointingDevice: String, Codable, Sendable {
            case unknown
            case pen
            case cursor
            case eraser

            fileprivate var type: NSEvent.PointingDeviceType {
                switch self {
                case .unknown: .unknown
                case .pen: .pen
                case .cursor: .cursor
                case .eraser: .eraser
                }
            }
        }

        public var pointingDevice: PointingDevice = .pen
        public var deviceID: Int64 = 1
        public var pointingDeviceID: Int64 = 0
        public var tabletID: Int64 = 0
        public var systemTabletID: Int64 = 0
        public var vendorID: Int64 = 0
        public var vendorPointingDeviceType: Int64 = 0
        public var pointingDeviceSerialNumber: Int64 = 0
        public var uniqueID: Int64 = 0

        func point(_ sample: Sample, buttons: Int64, pressure: Double) -> (integers: [(CGEventField, Int64)], numbers: [(CGEventField, Double)]) {
            let tilt = sample.tilt ?? .zero
            let stated: [(CGEventField, Double?)] = [(.tabletEventRotation, sample.rotation), (.tabletEventTangentialPressure, sample.tangentialPressure)]
            return (
                [
                    (.mouseEventSubtype, Int64(CGEventMouseSubtype.tabletPoint.rawValue)), (.tabletEventDeviceID, deviceID), (.tabletEventPointButtons, buttons),
                    (.tabletEventPointZ, Int64((sample.absoluteZ ?? 0).rounded()))
                ], [(.tabletEventPointPressure, pressure), (.tabletEventTiltX, tilt.x), (.tabletEventTiltY, tilt.y)] + stated.compactMap { field, value in value.map { (field, $0) } }
            )
        }

        func proximity(_ edge: Edge, reporting samples: [Sample]) -> [(CGEventField, Int64)] {
            func reports(_ field: KeyPath<Sample, Double?>, _ mask: Int32) -> Int32 { samples.contains { $0[keyPath: field] != nil } ? mask : 0 }
            let capabilities =
                NX_TABLET_CAPABILITY_ABSXMASK | NX_TABLET_CAPABILITY_ABSYMASK | NX_TABLET_CAPABILITY_PRESSUREMASK | NX_TABLET_CAPABILITY_TILTXMASK | NX_TABLET_CAPABILITY_TILTYMASK
                | reports(\.absoluteZ, NX_TABLET_CAPABILITY_ABSZMASK) | reports(\.rotation, NX_TABLET_CAPABILITY_ROTATIONMASK)
                | reports(\.tangentialPressure, NX_TABLET_CAPABILITY_TANGENTIALPRESSUREMASK)
            return [
                (.tabletProximityEventEnterProximity, edge == .down ? 1 : 0), (.tabletProximityEventPointerType, Int64(pointingDevice.type.rawValue)), (.tabletProximityEventDeviceID, deviceID),
                (.tabletProximityEventCapabilityMask, Int64(capabilities)), (.tabletProximityEventPointerID, pointingDeviceID), (.tabletProximityEventTabletID, tabletID),
                (.tabletProximityEventSystemTabletID, systemTabletID), (.tabletProximityEventVendorID, vendorID), (.tabletProximityEventVendorPointerType, vendorPointingDeviceType),
                (.tabletProximityEventVendorPointerSerialNumber, pointingDeviceSerialNumber), (.tabletProximityEventVendorUniqueID, uniqueID)
            ]
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct PressTiming: Hashable, Sendable {
        public static let once = Self()

        @Init(default: Duration.zero) public let hold: Duration
        @Init(default: 1) public let count: Int
        public let every: Duration?
        @Init(default: Duration.zero) public let jitter: Duration
        public let edge: Edge?

        fileprivate init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: Field.self)
            try self.init(
                hold: fields.decodeIfPresent(Milliseconds.self, forKey: .hold)?.duration ?? Self.once.hold, count: fields.decode(forKey: .count, as: Int.self, default: Self.once.count),
                every: fields.decodeIfPresent(Milliseconds.self, forKey: .every)?.duration, jitter: fields.decodeIfPresent(Milliseconds.self, forKey: .jitter)?.duration ?? Self.once.jitter,
                edge: fields.decode(forKey: .edge))
        }

        var isSinglePress: Bool { edge == nil && count == 1 && hold == .zero }
    }

    @CasePathable @dynamicMemberLookup public enum PointerTarget: Decodable, Hashable, Sendable {
        case element(ElementReference)
        case point(Sample)

        public init(from decoder: any Decoder) throws(any Error) {
            self = try decoder.singleValueContainer().decodeIfMatching(ElementReference.self).map(Self.element) ?? .point(Sample(from: decoder))
        }
    }

    // --- [OUTCOMES]

    public struct StepOutcome: Editable, Encodable, Equatable, Sendable {
        public enum Proof: String, Encodable, Sendable {
            case accepted
            case change
            case value
            case scrollLimit
            case delivered
            case posted
            case unanswered
            case exit
            case unchanged
            case skipped
        }

        public struct InputDelivery: Encodable, Equatable, Sendable {
            public let posted: Int
            public let processReceipt: Bool
            public let receivedEvent: Int?
            public let uncertain: Bool
        }

        @MemberwiseInit(.public) public struct Attempt: CustomStringConvertible, Encodable, Equatable, Sendable {
            public let route: InputRoute.Kind
            public let failure: AutomationError

            public var description: String { "\(route.rawValue) \(failure.reason)" }
        }

        public struct PopUp: Encodable, Equatable, Sendable {
            public let window: CGWindowID
            public let closed: Bool
        }

        public struct Resolved: Encodable, Equatable, Sendable {
            public enum Effect: String, Encodable, Sendable {
                case pressed
                case selected
                case focused
            }

            public let ref: Int
            public let effect: Effect
        }

        public struct Scrolled: Encodable, Equatable, Sendable {
            public struct Row: Encodable, Equatable, Sendable {
                public let index: Int
                public let label: String?
            }

            public let horizontal: Double?
            public let vertical: Double?
            public let rows: Int?
            public let showing: [Row]
        }

        public struct Evidence: Encodable, Equatable, Sendable {
            public enum Change: String, Encodable, Sendable {
                case value
                case selection
                case title
                case expanded
                case focused
                case opened
                case closed
                case window
                case drawn
            }

            public let ref: Int?
            public let change: Change
        }

        public struct Disturbance: Encodable, Equatable, Sendable {
            public enum Invariant: String, Encodable, Sendable {
                case pointer
                case front
                case keyFocus
                case keyWindow
                case windowOrder
                case windowFrame
            }

            public let invariant: Invariant
            public let repaired: Bool
        }

        public internal(set) var proof: Proof
        public internal(set) var frame: CGRect?
        public internal(set) var route: InputRoute?
        public internal(set) var inputDelivery: InputDelivery?
        public internal(set) var pasteboardPreparation: Int?
        public internal(set) var tried: [Attempt] = []
        public internal(set) var observationFailure: AutomationError?
        public internal(set) var activation: ApplicationSession.ActivationState?
        public internal(set) var popUps: [PopUp] = []
        public internal(set) var scrolled: Scrolled?
        public internal(set) var resolved: Resolved?
        public internal(set) var evidence: Evidence?
        public internal(set) var openedContainer: Int?
        public internal(set) var restored: AutomationError?
        public internal(set) var blockedBy: Int?
        public internal(set) var disturbed: [Disturbance] = []

        var isUnanswered: Bool { proof == .unanswered || proof == .posted && inputDelivery?.uncertain == true }
    }

    // --- [SCHEMA]

    public enum Field: String, CodingKey, Hashable, Sendable {
        case action
        case to
        case key
        case text
        case modifiers
        case pointer
        case path
        case button
        case by
        case hold
        case count
        case every
        case jitter
        case edge
        case range

        func refusal(_ rule: String, at codingPath: [any CodingKey]) -> DecodingError { .dataCorrupted(DecodingError.Context(codingPath: codingPath + [self], debugDescription: rule)) }
    }

    public enum Rule: Hashable, Sendable, CustomStringConvertible {
        case textRequiredForReplacement
        case negativeRangeStart
        case invalidRowRange
        case invalidQueryBounds(maxProjectedAttributes: Int)
        case durationOutOfRange(field: Field, value: Duration, allowed: ClosedRange<Duration>)
        case countOutOfRange(Int, allowed: ClosedRange<Int>)
        case exceedsReplyDeadline(duration: Duration, limit: Duration)
        case intervalShorterThanHoldAndJitter(every: Duration, minimum: Duration)
        case jitterRequiresInterval(Duration)
        case emptyText
        case multiCharacterShortcutModifiers
        case multiCharacterSingleEdge
        case multiCharacterHold
        case emptyHoldModifiers
        case pathIncompatibleWithScroll(pointCount: Int)
        case coordinatesOutOfRange(limit: Int32)
        case wheelDeltaOutOfRange(Double, limit: Int32)
        case buttonOutOfRange(Int, limit: Int)
        case incompletePenPath
        case penIncompatibleWithScroll
        case penMetricsOutOfRange

        public var description: String {
            switch self {
            case .textRequiredForReplacement: "range replacement requires text"
            case .negativeRangeStart: "the start of the character range must be nonnegative"
            case .invalidRowRange: "row offset and count must describe a nonnegative range within Int"
            case .invalidQueryBounds(let limit): "offset and depth must be nonnegative, limit must be positive, and at most \(limit) attributes can be projected"
            case .durationOutOfRange(let field, let value, let allowed): "\(field.rawValue) \(value) must be within \(allowed)"
            case .countOutOfRange(let value, let allowed): "count \(value) must be within \(allowed)"
            case .exceedsReplyDeadline(let duration, let limit): "step duration \(duration) exceeds \(limit.components.seconds)s reply deadline"
            case .intervalShorterThanHoldAndJitter(let every, let minimum): "every \(every) must be at least hold plus jitter \(minimum)"
            case .jitterRequiresInterval(let jitter): "jitter \(jitter) requires every"
            case .emptyText: "text must not be empty"
            case .multiCharacterShortcutModifiers: "multi-character text cannot use command or control modifiers"
            case .multiCharacterSingleEdge: "multi-character text cannot specify a single edge"
            case .multiCharacterHold: "multi-character text cannot specify hold"
            case .emptyHoldModifiers: "hold requires at least one modifier"
            case .pathIncompatibleWithScroll(let count): "path of \(count) points cannot be combined with wheel scroll"
            case .coordinatesOutOfRange(let limit): "pointer coordinates exceed \(limit)"
            case .wheelDeltaOutOfRange(let delta, let limit): "wheel delta \(delta) must be in 1..<\(limit)"
            case .buttonOutOfRange(let button, let limit): "button \(button) must be in 0..<\(limit)"
            case .incompletePenPath: "pen data must be present on every point in path"
            case .penIncompatibleWithScroll: "pen data cannot be combined with wheel scroll"
            case .penMetricsOutOfRange: "pen pressure must be in 0...1, tilt and tangential pressure in -1...1, rotation finite and absolute z within \(Int32.max)"
            }
        }
    }

    fileprivate enum WireValue: Decodable {
        case content(Pasteboard.Content)
        case scalar(AttributeScalar)

        init(from decoder: any Decoder) throws(any Error) {
            let isTagged = (try? decoder.container(keyedBy: StringCodingKey.self))?.contains("_tag") == true
            self = try isTagged ? .content(Pasteboard.Content(from: decoder)) : .scalar(AttributeScalar(from: decoder))
        }
    }

    @TaggedDecodable fileprivate enum Wire {
        case key(key: Key?, text: String?, at: ElementReference?, modifiers: Set<Modifier> = [], from: InputRoute.Kind?)

        case pointer(
            pointer: ActionStep.PointerTarget, path: [ActionStep.PointerTarget] = [], by: ActionStep.ScrollDistance?, button: ActionStep.PressedButton = .init(button: .left),
            unit: ActionStep.ScrollUnit = .pixel, modifiers: Set<Modifier> = [], stylus: ActionStep.Stylus = .init(), windows: [CGWindowID] = [], from: InputRoute.Kind?)

        case press(at: ElementReference, action: String?, to: ActionStep.WireValue?, range: ActionStep.TextRange?, from: InputRoute.Kind?)
        case hold(modifiers: Set<Modifier>, hold: Milliseconds)
    }

    fileprivate struct ScrollDistance: Decodable {
        let axes: SIMD3<Double>

        init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            let numbers = try value.decode([Double].self)
            try DecodingError.require((2...3).contains(numbers.count), .dataCorruptedError(in: value, debugDescription: "\(numbers) is not [horizontal, vertical, depth?]"))
            axes = SIMD3(numbers[0], numbers[1], numbers.dropFirst(2).first ?? 0)
        }
    }

    fileprivate struct PressedButton: Decodable {
        private static let hover = "none"

        let button: MouseButton?

        init(button: MouseButton?) { self.button = button }

        init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            let name = try value.decodeIfMatching(String.self)
            let number = try name.flatMap { Int($0) } ?? value.decodeIfMatching(Int.self)
            button = name.flatMap { MouseButton.names[$0] } ?? number.flatMap(MouseButton.init(rawValue:))
            try DecodingError.require(
                button != nil || name == Self.hover,
                .dataCorruptedError(in: value, debugDescription: "Expected \(MouseButton.names.keys.joined(separator: ", ")), \(Self.hover), or a native button index"))
        }
    }

    fileprivate enum ScrollUnit: String, Decodable {
        case pixel
        case line

        var unit: CGScrollEventUnit {
            switch self {
            case .pixel: .pixel
            case .line: .line
            }
        }
    }
}

struct Milliseconds: Decodable, Sendable {
    let duration: Duration

    init(from decoder: any Decoder) throws(any Error) { duration = .milliseconds(try decoder.decode(within: 0...Double(Int.max))) }
}

extension ActionStep {
    public init(from decoder: any Decoder) throws(any Error) {
        let at = decoder.codingPath
        do {
            switch try Wire(from: decoder) {
            case .key(let key, let text, let target, let modifiers, let route):
                let timing = try PressTiming(from: decoder)
                self =
                    switch (key, text) {
                    case (_?, _?): throw Field.text.refusal("key and text cannot both be set", at: at)
                    case (nil, nil): throw DecodingError.keyNotFound(Field.key, DecodingError.Context(codingPath: at, debugDescription: "No value associated with key \(Field.key.rawValue)"))
                    case (let key?, nil): try .key(key, modifiers, timing: timing, into: target, from: route)
                    case (nil, let text?): try .type(text, modifiers, timing: timing, into: target, from: route)
                    }
            case .pointer(let head, let tail, let distance, let pressed, let unit, let modifiers, let stylus, let windows, let route):
                let timing = try PressTiming(from: decoder)
                self =
                    switch distance {
                    case let distance?: try .scroll(by: distance.axes, at: head, unit: unit.unit, through: tail, modifiers: modifiers, timing: timing, windows: windows, from: route)
                    case nil: try .pointer(at: head, button: pressed.button, through: tail, modifiers: modifiers, timing: timing, stylus: stylus, windows: windows, from: route)
                    }
            case .press(let target, let name, let value, let range, let route):
                let action = name.map(NSAccessibility.Action.init(rawValue:)) ?? .press
                self =
                    switch (action, value, range) {
                    case (.raise, _, _), (_, nil, nil): .press(target, action: action, from: route)
                    case (_, .scalar(.text(let text))?, let range?): try .replace(range, in: target, with: text, from: route)
                    case (_, _?, _?): throw AutomationError.invalidStep(field: .to, rules: [.textRequiredForReplacement])
                    case (_, nil, let range?): try .select(range, in: target, from: route)
                    case (_, .scalar(let value)?, nil): .set(target, to: value, from: route)
                    case (_, .content(let content)?, nil): .copy(content, to: target, from: route)
                    }
            case .hold(let modifiers, let hold): self = try .hold(modifiers, for: hold.duration)
            }
            try requireDuration(within: ActionPolicy.InputTiming.standard.replyLimit)
        } catch AutomationError.invalidStep(let field, let rules) { throw field.refusal(rules.map(\.description).joined(separator: "; "), at: at) } catch let failure as AutomationError {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: at, debugDescription: failure.localizedDescription, underlyingError: failure))
        }
    }

    func requireDuration(within limit: Duration) throws(AutomationError) { try action[case: \.input]?.0.timing.requireDuration(within: limit) }

    // --- [ELEMENTS]

    public static func arrange(_ arrangement: WindowLayoutAction, at target: ElementReference, motion: FrameMotion = .instant) -> Self {
        Self(.arrange(arrangement, motion: motion), on: target, from: .accessibility)
    }

    public static func press(_ target: ElementReference, action: NSAccessibility.Action = .press, from route: InputRoute.Kind? = nil) -> Self { Self(.press(action), on: target, from: route) }

    public static func set(_ target: ElementReference, to value: AttributeScalar, from route: InputRoute.Kind? = nil) -> Self { Self(.set(value), on: target, from: route) }
    public static func copy(_ content: Pasteboard.Content, to target: ElementReference, from route: InputRoute.Kind? = nil) -> Self { Self(.copy(content), on: target, from: route) }

    public static func select(_ range: TextRange, in target: ElementReference, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(.select(try range.checked()), on: target, from: route)
    }

    public static func replace(_ range: TextRange, in target: ElementReference, with text: String, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(.replace(try range.checked(), with: text), on: target, from: route)
    }

    // --- [INPUT]

    public static func key(
        _ key: Key, _ modifiers: Set<Modifier> = [], timing: PressTiming = .once, into target: ElementReference? = nil, from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { try Input<PointerTarget>(.key(key), modifiers: modifiers, timing: timing).step(on: target, from: route) }

    public static func type(
        _ text: String, _ modifiers: Set<Modifier> = [], timing: PressTiming = .once, into target: ElementReference? = nil, from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { try Input<PointerTarget>(.text(text), modifiers: modifiers, timing: timing).step(on: target, from: route) }

    public static func pointer(
        at target: PointerTarget, button: MouseButton? = .left, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], timing: PressTiming = .once, stylus: Stylus = .init(),
        windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self {
        let contact = button.map(InputContact.button) ?? .hover
        return try Input<PointerTarget>(contact, along: [target] + path, modifiers: modifiers, timing: timing, stylus: stylus).step(windows: windows, from: route)
    }

    public static func scroll(
        by distance: SIMD3<Double>, at target: PointerTarget, unit: CGScrollEventUnit = .pixel, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], timing: PressTiming = .once,
        windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { try Input<PointerTarget>(.wheel(by: distance, unit: unit), along: [target] + path, modifiers: modifiers, timing: timing).step(windows: windows, from: route) }

    public static func hold(_ modifiers: Set<Modifier>, for duration: Duration) throws(AutomationError) -> Self {
        try Input<PointerTarget>(.modifiers, modifiers: modifiers, timing: PressTiming(hold: duration)).step()
    }
}

extension ActionStep.TextRange {
    fileprivate func checked() throws(AutomationError) -> Self {
        switch self {
        case .characters(let span) where span.lowerBound < 0: throw .invalidStep(field: .range, rules: [.negativeRangeStart])
        case .characters, .text: self
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.PressTiming {
    fileprivate func violations(outside allowed: ClosedRange<Duration>) -> [(key: ActionStep.Field, rule: ActionStep.Rule)] {
        let fields: [(ActionStep.Field, Duration)] = [(.hold, hold), (.every, every ?? .zero), (.jitter, jitter)]
        return fields.compactMap { key, value in allowed.contains(value) ? nil : (key, .durationOutOfRange(field: key, value: value, allowed: allowed)) }
    }

    fileprivate func requireDuration(within limit: Duration) throws(AutomationError) {
        let refused = violations(outside: .zero...limit)
        try refused.first.map { AutomationError.invalidStep(field: $0.key, rules: refused.map(\.rule)) }?.raise()
        let maximum = max(1, Int(exactly: (limit / .milliseconds(1)).rounded(.down)) ?? Int.max)
        try AutomationError.require(count <= maximum, .invalidStep(field: .count, rules: [.countOutOfRange(count, allowed: 1...maximum)]))
        let repeatSpan = every ?? .zero
        try AutomationError.require(repeatSpan <= (.seconds(Int64.max) - hold) / max(1, count - 1), .pastReplyDeadline(limit))
        let run = repeatSpan * (count - 1) + hold
        try AutomationError.require(run <= limit, .invalidStep(field: .every, rules: [.exceedsReplyDeadline(duration: run, limit: limit)]))
    }
}

extension Input<ActionStep.PointerTarget> {
    fileprivate func step(on target: ElementReference? = nil, windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil) throws(AutomationError) -> ActionStep {
        let shortcut = !modifiers.isDisjoint(with: [.command, .control])
        let keyed = timing.edge != nil || timing.hold > .zero || shortcut
        let typed: InputContact =
            switch contact {
            case .key(.code(Key.unmappedCode)): throw .invalidValue(.number(Double(Key.unmappedCode)))
            case .text(let text) where keyed && !text.isEmpty && text.dropFirst().isEmpty: .key(timing.edge == nil ? Key(Character(text)) : .character(Character(text)))
            case .button, .hover, .wheel, .key, .text, .modifiers: contact
            }
        let durations = Duration.zero...Duration.milliseconds(Int.max)
        let spacing = min(max(timing.hold, .zero), durations.upperBound) + min(max(timing.jitter, .zero), durations.upperBound)
        let multi = keyed && typed.text?.isEmpty == false
        let samples = path.compactMap(\.point)
        let penned = samples.count(where: \.usesPen)
        let plane = Double(Int32.max)
        let turn = typed.wheel?.by
        let reach = turn.map { by in by.indices.map { by[$0].magnitude }.reduce(0) { widest, axis in axis.isFinite ? max(widest, axis) : .infinity }.rounded() }
        let isEndingScroll = isPixelLift && turn == .zero
        let offPlane = samples.contains { sample in !(-plane...plane).contains(sample.at.x) || !(-plane...plane).contains(sample.at.y) }
        let isOversized = reach.map { reach in !(1..<plane).contains(reach) } == true
        let every = timing.every ?? spacing
        let (isScroll, usesPen) = (reach != nil, penned > 0)
        let unmapped = typed.button.flatMap { button in button.cgMouseButton == nil ? button.rawValue : nil }
        let violations: [(broken: Bool, key: ActionStep.Field, rule: ActionStep.Rule)] = [
            (timing.count < 1, .count, .countOutOfRange(timing.count, allowed: 1...Int.max)), (every < spacing, .every, .intervalShorterThanHoldAndJitter(every: every, minimum: spacing)),
            (timing.every == nil && timing.jitter > .zero, .jitter, .jitterRequiresInterval(timing.jitter)), (typed.text?.isEmpty == true, .text, .emptyText),
            (multi && shortcut, .modifiers, .multiCharacterShortcutModifiers), (multi && timing.edge != nil, .edge, .multiCharacterSingleEdge),
            (multi && timing.hold > .zero, .hold, .multiCharacterHold), (typed == .modifiers && modifiers.isEmpty, .modifiers, .emptyHoldModifiers),
            (isScroll && path.count > 1, .path, .pathIncompatibleWithScroll(pointCount: path.count)), (offPlane, .pointer, .coordinatesOutOfRange(limit: Int32.max)),
            (isOversized && !isEndingScroll, .by, .wheelDeltaOutOfRange(reach ?? 0, limit: Int32.max)),
            (unmapped != nil, .button, .buttonOutOfRange(unmapped ?? 0, limit: MouseButton.quartzButtons.count)), (usesPen && penned < path.count, .path, .incompletePenPath),
            (usesPen && isScroll, .by, .penIncompatibleWithScroll), (!samples.allSatisfy(\.isWithinPenRange), .pointer, .penMetricsOutOfRange)
        ]
        let refused = timing.violations(outside: durations) + violations.compactMap { $0.broken ? (key: $0.key, rule: $0.rule) : nil }
        return switch refused.first {
        case let first?: throw .invalidStep(field: first.key, rules: refused.map(\.rule))
        case nil: ActionStep(.input(Self(typed, along: path, modifiers: modifiers, timing: timing, stylus: stylus), windows: windows), on: target, from: route)
        }
    }
}
