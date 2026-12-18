public import AppKit
public import CasePaths
public import CoreGraphics
public import Desktop
public import Encoding
internal import Foundation
public import Keyboard
public import Pointer
public import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public enum WindowLayoutAction: Sendable {
    case place(WindowPlacement)
    case undo
    case redo
    case cycle(id: String, placements: [WindowPlacement], transition: CycleTransition)
    case stash(WindowPlacement, display: DisplayFrame, edge: DisplayDirection, peek: Double)
    case peek
    case reveal
    case restore(display: DisplayFrame? = nil)
}

public struct ActionPolicy: Sendable {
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

    public struct InputTiming: Equatable, Sendable {
        public static let standard = Self()

        public var replyLimit: Duration
        public var maximumCadence: Duration
        public var textStrokeSpacing: Duration
        public var dragStepPoints: Double
        public var dragStepRange: ClosedRange<Int>
        public var settle: Duration

        public init(
            replyLimit: Duration = .seconds(120), maximumCadence: Duration = .milliseconds(80), textStrokeSpacing: Duration = .milliseconds(1), dragStepPoints: Double = 24,
            dragStepRange: ClosedRange<Int> = 3...12, settle: Duration = .milliseconds(250)
        ) {
            (self.replyLimit, self.maximumCadence, self.textStrokeSpacing, self.dragStepPoints, self.dragStepRange, self.settle) = (
                replyLimit, maximumCadence, textStrokeSpacing, dragStepPoints, dragStepRange, settle
            )
        }
    }

    public var stepLimit = 256
    public var rowSearchBudget = 256
    public var menuDepth = 64
    public var hostDepth = 16
    public var landingTolerance: CGFloat = 4
    public var frameTolerance: CGFloat = 1
    public var resizeMargin: CGFloat = 4
    public var observations: Set<Observation> = []
    public var through: InputRoute.Kind?
    public var batch: Batch = .sequential
    public var inputTiming = InputTiming.standard

    var frameWrite: FrameWritePolicy { FrameWritePolicy(verifyReadBack: true, readBackTolerance: frameTolerance) }
    var animatedFrameWrite: FrameWritePolicy { FrameWritePolicy(mode: frameWrite.mode, suspendEnhancedUserInterface: false, readBackTolerance: frameWrite.readBackTolerance) }

    public init() {}
}

public struct ActionStep: Decodable, Sendable, CustomStringConvertible {
    // --- [CONSTANTS]

    static let once = Input.Schedule(count: 1, every: nil, jitter: .zero)
    static let everyEdge = Set(Edge.allCases)

    // --- [STEP]

    enum Action: Sendable {
        case arrange(ref: Int, arrangement: WindowLayoutAction, motion: WindowMotion)
        case press(ref: Int, action: NSAccessibility.Action)
        case set(ref: Int, value: AttributeValue.Scalar)
        case select(ref: Int, range: TextRange)
        case replace(ref: Int, range: TextRange, text: String)
        case input(contact: Input.Contact, path: [PointerTarget], focus: Int?, hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<Edge>, windows: [CGWindowID])

        var ref: Int? {
            switch self {
            case .arrange(let ref, _, _), .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _): ref
            case .input(_, let path, let focus, _, _, _, _, _): focus ?? path.first?.binding
            }
        }
    }

    let action: Action
    let from: InputRoute.Kind?
    let reference: ElementReference?

    init(action: Action, from: InputRoute.Kind?, reference: ElementReference? = nil) { (self.action, self.from, self.reference) = (action, from, reference) }

    public var description: String {
        switch action {
        case .arrange(let ref, _, _): "arrange window at ref \(ref)"
        case .press(_, let action): action.rawValue
        case .set(_, let value): "set \(value)"
        case .select(_, let range): "select \(range)"
        case .replace(_, let range, let text): "replace \(range) with \(text.debugDescription)"
        case .input(let contact, let path, _, _, let modifiers, let schedule, let edges, _): Self.gesture(contact, path, modifiers, schedule, edges)
        }
    }

    private static func gesture(_ contact: Input.Contact, _ path: [PointerTarget], _ modifiers: Set<Modifier>, _ schedule: Input.Schedule, _ edges: Set<Edge>) -> String {
        let pen = path.contains { target in target[case: \.point].map { sample in sample.pressure != nil || sample.tilt != nil } == true }
        let lead = path.count > 1 ? "from" : "at"
        let (gesture, times): (String, Int) =
            switch (contact, edges.count == 1 ? edges.first : nil) {
            case (_, let edge?): ("\(contact) \(edge.rawValue)", schedule.count)
            case (.button, nil) where path.count > 1 && pen: ("pen stroke", 1)
            case (.button, nil) where path.count > 1: ("\(contact) drag", 1)
            case (.button, nil) where schedule.count == 2: ("\(contact) double click", 1)
            case (.button, nil): ("\(contact) click", schedule.count)
            case (.hover, nil), (.wheel, nil), (.key, nil), (.text, nil), (.modifiers, nil): ("\(contact)", schedule.count)
            }
        let parts: [String?] = [
            gesture, modifiers.isEmpty ? nil : "+\(Modifier.allCases.filter(modifiers.contains).map(\.rawValue).joined(separator: "+"))",
            path.first?[case: \.point].map { sample in "\(lead) \(sample)" }, path.dropFirst().last?[case: \.point].map { sample in "to \(sample)" }, times > 1 ? "x\(times)" : nil
        ]
        return parts.compactMap(\.self).joined(separator: " ")
    }

    // --- [ARGUMENTS]

    public enum Edge: String, CaseIterable, Decodable, Hashable, Sendable {
        case down
        case up
    }

    public struct Sample: Hashable, Sendable, CustomStringConvertible {
        public let at: SIMD2<Double>
        public let pressure: Double?
        public let tilt: SIMD2<Double>?

        public init(at: SIMD2<Double>, pressure: Double? = nil, tilt: SIMD2<Double>? = nil) { (self.at, self.pressure, self.tilt) = (at, pressure, tilt) }

        static func aimed(within frame: CGRect?, at activation: CGPoint?) -> Self? {
            let point: CGPoint? =
                switch (frame, activation) {
                case (let frame?, let activation?) where !frame.isEmpty && frame.contains(activation): activation
                case (let frame?, _) where !frame.isEmpty: CGPoint(x: frame.midX, y: frame.midY)
                case (_, _): nil
                }
            return point.flatMap { point in Float(point.x).isFinite && Float(point.y).isFinite ? Self(at: SIMD2(point.x, point.y)) : nil }
        }

        public var description: String { at.coordinates }
    }

    public struct Pacing: Hashable, Sendable {
        public static let once = Self()

        let hold: Duration
        let count: Int
        let every: Duration?
        let jitter: Duration
        let edge: Edge?

        public init(hold: Duration = .zero, count: Int = 1, every: Duration? = nil, jitter: Duration = .zero, edge: Edge? = nil) {
            (self.hold, self.count, self.every, self.jitter, self.edge) = (hold, count, every, jitter, edge)
        }
    }

    public enum Button: RawRepresentable, Decodable, Hashable, Sendable {
        case mouse(MouseButton)
        case hover

        public static let left = Self.mouse(.left)
        public static let right = Self.mouse(.right)
        public static let center = Self.mouse(.center)

        public init?(rawValue: String) {
            switch rawValue {
            case "left": self = .left
            case "right": self = .right
            case "middle": self = .center
            case "none": self = .hover
            default:
                switch Int(rawValue).flatMap(MouseButton.init(rawValue:)) {
                case let button?: self = .mouse(button)
                case nil: return nil
                }
            }
        }

        public var rawValue: String {
            switch self {
            case .mouse(.left): "left"
            case .mouse(.right): "right"
            case .mouse(.center): "middle"
            case .mouse(let button): String(button.rawValue)
            case .hover: "none"
            }
        }

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let value = try decoder.singleValueContainer()
                return switch try value.decodeIfMatching(Int.self).flatMap(MouseButton.init(rawValue:)).map(Self.mouse) ?? value.decodeIfMatching(String.self).flatMap(Self.init(rawValue:)) {
                case let button?: button
                case nil: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected left, right, middle, none, or a native button index")
                }
            }
        }

        var contact: Input.Contact {
            get throws(AutomationError) {
                switch self {
                case .hover: .hover
                case .mouse(let button):
                    switch CGMouseButton(rawValue: UInt32(button.rawValue)) {
                    case let mouse?: .button(mouse)
                    case nil: throw .init(.invalidValue(.number(Double(button.rawValue))))
                    }
                }
            }
        }
    }

    @CasePathable public enum PointerTarget: Decodable, Hashable, Sendable {
        case element(ref: Int)
        case scoped(ElementReference)
        case point(Sample)

        var binding: Int? {
            switch self {
            case .element(let ref): ref
            case .scoped(let reference): reference.binding
            case .point: nil
            }
        }

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let value = try decoder.singleValueContainer()
                return switch try value.decodeIfMatching(Int.self) {
                case let ref?: .element(ref: ref)
                case nil:
                    switch try value.decodeIfMatching(ElementReference.self) {
                    case let scoped?: .scoped(scoped)
                    case nil:
                        switch try value.decode([Double].self) {
                        case let numbers where [2, 3, 5].contains(numbers.count):
                            .point(Sample(at: SIMD2(numbers[0], numbers[1]), pressure: numbers.dropFirst(2).first, tilt: numbers.count == 5 ? SIMD2(numbers[3], numbers[4]) : nil))
                        case let numbers: throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(numbers) is not a ref or [x, y, pressure?, tiltX?, tiltY?]")
                        }
                    }
                }
            }
        }
    }

    public enum TextRange: Decodable, Hashable, Sendable, CustomStringConvertible {
        case characters(Range<Int>)
        case text(String)

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let value = try decoder.singleValueContainer()
                return switch try value.decodeIfMatching(String.self) {
                case let text?: .text(text)
                case nil:
                    switch try value.decode(Control.TextRange.self) {
                    case let span where span.location >= 0 && (0...Int.max - span.location).contains(span.length): .characters(span.location..<span.location + span.length)
                    case let span: throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(span) is not text or {location, length} within \(Int.max)")
                    }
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

    public enum WindowMotion: Sendable {
        case immediate
        case animated
    }

    // --- [PLANNING]

    public struct StepOutcome: Encodable, Equatable, Sendable {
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
        }

        public struct Attempt: Encodable, Equatable, Sendable, ErrorFactFormattable {
            public let route: InputRoute.Kind
            public let failure: AutomationError

            public init(route: InputRoute.Kind, failure: AutomationError) {
                self.route = route
                self.failure = failure
            }

            public func formattedFact() -> String? { [route.rawValue, formatErrorFact(failure.reason)].compactMap(\.self).joined(separator: " ") }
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

        private enum CodingKeys: CodingKey {
            case proof
            case frame
            case route
            case inputDelivery
            case tried
            case activation
            case popUps
            case scrolled
            case resolved
            case evidence
            case openedContainer
            case restored
            case blockedBy
            case disturbed
        }

        public internal(set) var proof: Proof
        public internal(set) var frame: CGRect?
        public internal(set) var route: InputRoute?
        public internal(set) var inputDelivery: InputDelivery?
        public internal(set) var tried: [Attempt] = []
        public internal(set) var activation: ApplicationSession.ActivationState?
        public internal(set) var popUps: [PopUp] = []
        public internal(set) var scrolled: Scrolled?
        public internal(set) var resolved: Resolved?
        public internal(set) var evidence: Evidence?
        public internal(set) var openedContainer: Int?
        public internal(set) var restored: AutomationError?
        public internal(set) var blockedBy: Int?
        public internal(set) var disturbed: [Disturbance] = []

        consuming func with(_ edit: (inout Self) -> Void) -> Self {
            edit(&self)
            return self
        }
    }

    enum Scrolling {
        case writing
        case reading
        case reporting
    }

    @CasePathable enum ReadBack {
        case posting
        case change
        case pixels
        case value(attribute: NSAccessibility.Attribute, before: AttributeValue.Scalar?, after: AttributeValue.Scalar, masked: Bool = false)
        case position(before: [Double])

        init(contact: Input.Contact, edges: Set<Edge>, observing: Set<ActionPolicy.Observation> = []) {
            self =
                switch contact {
                case .button, .key, .text, .wheel: edges == ActionStep.everyEdge ? .change : .posting
                case .hover where observing.contains(.pixels): .pixels
                case .hover, .modifiers: .posting
                }
        }
    }

    struct PressExpectation: Sendable {
        let checkMark: Bool
        let beforeMark: String?
        let beforeValue: AttributeValue.Scalar?
    }

    @CasePathable enum ExecutionPlan {
        case proven(StepOutcome.Proof)
        case answered(ReadBack)
        case pressing(element: AXElementHandle, action: NSAccessibility.Action, readBack: ReadBack?, expectation: PressExpectation)
        case posting(route: InputRoute, inputs: [Input], readBack: ReadBack)
        case opening(action: NSAccessibility.Action)
    }

    struct Planned {
        var window: CGWindowID?
        let plan: ExecutionPlan
        var tried: [StepOutcome.Attempt] = []
        var focusRef: Int?
        var frame: CGRect?
        var restored: AutomationError?

        consuming func with(_ edit: (inout Self) -> Void) -> Self {
            edit(&self)
            return self
        }

        func reading(_ readBack: ReadBack, after earlier: [StepOutcome.Attempt]) -> Self? {
            switch plan {
            case .posting(let route, let inputs, _):
                Self(window: window, plan: .posting(route: route, inputs: inputs, readBack: readBack), tried: earlier + tried, focusRef: focusRef, frame: frame, restored: restored)
            case .pressing(let element, let action, _, let expectation):
                Self(
                    window: window, plan: .pressing(element: element, action: action, readBack: readBack, expectation: expectation), tried: earlier + tried, focusRef: focusRef, frame: frame,
                    restored: restored)
            case .proven, .answered: Self(window: window, plan: .answered(readBack), tried: earlier + tried, frame: frame, restored: restored)
            case .opening: nil
            }
        }
    }

    struct HeldContact: Sendable {
        let clickState: Int64
        let route: InputRoute
        let release: InputRoute.Release
    }

    // --- [DECODING]

    fileprivate struct WireReference: Decodable {
        let binding: Int
        let reference: ElementReference?

        init(from decoder: any Decoder) throws(DecodingError) {
            (binding, reference) = try DecodingError.converting(at: decoder.codingPath) {
                let value = try decoder.singleValueContainer()
                switch try value.decodeIfMatching(Int.self) {
                case let binding?: return (binding, nil)
                case nil:
                    let reference = try value.decode(ElementReference.self)
                    return (reference.binding, reference)
                }
            }
        }

        func scope(_ step: ActionStep) -> ActionStep { ActionStep(action: step.action, from: step.from, reference: reference) }
    }

    @TaggedDecodable fileprivate enum Wire {
        case key(
            key: Key?, text: String?, at: ActionStep.WireReference?, modifiers: Set<Modifier>?, hold: ActionStep.Milliseconds?, count: Int?, every: ActionStep.Milliseconds?,
            jitter: ActionStep.Milliseconds?, edge: ActionStep.Edge?, from: InputRoute.Kind?)
        case pointer(
            pointer: ActionStep.PointerTarget, path: [ActionStep.PointerTarget]?, by: SIMD2<Double>?, button: ActionStep.Button?, unit: ActionStep.ScrollUnit?, modifiers: Set<Modifier>?,
            windows: [CGWindowID]?, hold: ActionStep.Milliseconds?, count: Int?, every: ActionStep.Milliseconds?, jitter: ActionStep.Milliseconds?, edge: ActionStep.Edge?, from: InputRoute.Kind?)
        case press(at: ActionStep.WireReference, action: String?, to: AttributeValue.Scalar?, range: ActionStep.TextRange?, from: InputRoute.Kind?)
        case hold(modifiers: Set<Modifier>, hold: ActionStep.Milliseconds)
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

    fileprivate struct Milliseconds: Decodable {
        let duration: Duration

        init(from decoder: any Decoder) throws(DecodingError) { duration = .milliseconds(try decoder.decode(within: 0...Input.replyLimit / .milliseconds(1))) }
    }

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
        case disallowedAction(NSAccessibility.Action)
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
        case pathIncompatibleWithScrollOrRepeat(pointCount: Int)
        case coordinatesOutOfRange(limit: Int32)
        case wheelDeltaOutOfRange(Double, limit: Int32)
        case penRequiresLeftButton
        case incompletePenPath
        case penMetricsOutOfRange

        public var description: String {
            switch self {
            case .disallowedAction(let action): "\(action.rawValue) takes focus and is not allowed in press"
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
            case .pathIncompatibleWithScrollOrRepeat(let count): "path of \(count) points cannot be combined with wheel scroll or repeat"
            case .coordinatesOutOfRange(let limit): "pointer coordinates exceed \(limit)"
            case .wheelDeltaOutOfRange(let delta, let limit): "wheel delta \(delta) must be in 1..<\(limit)"
            case .penRequiresLeftButton: "pen data requires left mouse button"
            case .incompletePenPath: "pen data must be present on every point in path"
            case .penMetricsOutOfRange: "pen pressure must be in 0...1 and tilt in -1...1"
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [CONSTRUCTORS]

    public static func arrange(_ arrangement: WindowLayoutAction, at ref: Int, motion: WindowMotion = .immediate) -> Self {
        Self(action: .arrange(ref: ref, arrangement: arrangement, motion: motion), from: .accessibility)
    }

    public static func press(_ ref: Int, action: NSAccessibility.Action = .press, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        switch action {
        case .raise: throw .init(.invalidStep(field: .action, rules: [.disallowedAction(.raise)]))
        case let action: Self(action: .press(ref: ref, action: action), from: route)
        }
    }

    public static func set(_ ref: Int, to value: AttributeValue.Scalar, from route: InputRoute.Kind? = nil) -> Self { Self(action: .set(ref: ref, value: value), from: route) }

    public static func select(_ range: TextRange, in ref: Int, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: .select(ref: ref, range: try checked(range)), from: route)
    }

    public static func replace(_ range: TextRange, in ref: Int, with text: String, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: .replace(ref: ref, range: try checked(range), text: text), from: route)
    }

    public static func key(_ key: Key, _ modifiers: Set<Modifier> = [], pacing: Pacing = .once, into ref: Int? = nil, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: try input(.key(key), modifiers: modifiers, pacing: pacing, focus: ref), from: route)
    }

    public static func type(_ text: String, _ modifiers: Set<Modifier> = [], pacing: Pacing = .once, into ref: Int? = nil, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: try input(.text(text), modifiers: modifiers, pacing: pacing, focus: ref), from: route)
    }

    public static func pointer(
        at target: PointerTarget, button: Button = .left, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once, windows: [CGWindowID] = [],
        from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { Self(action: try input(button.contact, modifiers: modifiers, pacing: pacing, path: [target] + path, windows: windows), from: route) }

    public static func scroll(
        by distance: SIMD2<Double>, at target: PointerTarget, unit: CGScrollEventUnit = .pixel, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once,
        windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { Self(action: try input(.wheel(by: distance, unit: unit), modifiers: modifiers, pacing: pacing, path: [target] + path, windows: windows), from: route) }

    public static func hold(_ modifiers: Set<Modifier>, for duration: Duration) throws(AutomationError) -> Self {
        Self(action: try input(.modifiers, modifiers: modifiers, pacing: Pacing(hold: duration)), from: nil)
    }

    public static func arrange(_ arrangement: WindowLayoutAction, at ref: ElementReference, motion: WindowMotion = .immediate) -> Self {
        Self(action: .arrange(ref: ref.binding, arrangement: arrangement, motion: motion), from: .accessibility, reference: ref)
    }

    public static func key(_ key: Key, into ref: ElementReference, modifiers: Set<Modifier> = [], pacing: Pacing = .once, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: try input(.key(key), modifiers: modifiers, pacing: pacing, focus: ref.binding), from: route, reference: ref)
    }

    public static func type(_ text: String, into ref: ElementReference, modifiers: Set<Modifier> = [], pacing: Pacing = .once, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: try input(.text(text), modifiers: modifiers, pacing: pacing, focus: ref.binding), from: route, reference: ref)
    }

    public static func pointer(
        at target: ElementReference, button: Button = .left, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once, windows: [CGWindowID] = [],
        from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { try pointer(at: .scoped(target), button: button, through: path, modifiers: modifiers, pacing: pacing, windows: windows, from: route) }

    public static func scroll(
        by distance: SIMD2<Double>, at target: ElementReference, unit: CGScrollEventUnit = .pixel, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once,
        windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { try scroll(by: distance, at: .scoped(target), unit: unit, through: path, modifiers: modifiers, pacing: pacing, windows: windows, from: route) }

    public static func press(_ ref: ElementReference, action: NSAccessibility.Action = .press) throws(AutomationError) -> Self {
        let step = try press(ref.binding, action: action, from: .accessibility)
        return Self(action: step.action, from: step.from, reference: ref)
    }

    public static func set(_ ref: ElementReference, to value: AttributeValue.Scalar, from route: InputRoute.Kind? = nil) -> Self {
        Self(action: .set(ref: ref.binding, value: value), from: route, reference: ref)
    }

    public static func select(_ range: TextRange, in ref: ElementReference, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: .select(ref: ref.binding, range: try checked(range)), from: route, reference: ref)
    }

    public static func replace(_ range: TextRange, in ref: ElementReference, with text: String, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(action: .replace(ref: ref.binding, range: try checked(range), text: text), from: route, reference: ref)
    }

    // --- [DECODING]

    public init(from decoder: any Decoder) throws(DecodingError) {
        let at = decoder.codingPath
        let paced = { (hold: Milliseconds?, count: Int?, every: Milliseconds?, jitter: Milliseconds?, edge: Edge?) in
            Pacing(hold: hold?.duration ?? .zero, count: count ?? 1, every: every?.duration, jitter: jitter?.duration ?? .zero, edge: edge)
        }
        self =
            switch try Wire(from: decoder) {
            case .key(_?, _?, _, _, _, _, _, _, _, _): throw Field.text.refusal("key and text cannot both be set", at: at)
            case .key(nil, nil, _, _, _, _, _, _, _, _): throw DecodingError.keyNotFound(Field.key, DecodingError.Context(codingPath: at, debugDescription: "No value associated with key key"))
            case .key(let key?, nil, let ref, let modifiers, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in
                    let step = try Self.key(key, modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), into: ref?.binding, from: route)
                    return ref?.scope(step) ?? step
                }
            case .key(nil, let text?, let ref, let modifiers, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in
                    let step = try Self.type(text, modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), into: ref?.binding, from: route)
                    return ref?.scope(step) ?? step
                }
            case .pointer(let head, let tail, let distance?, _, let unit, let modifiers, let windows, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in
                    try .scroll(
                        by: distance, at: head, unit: unit?.unit ?? .pixel, through: tail ?? [], modifiers: modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), windows: windows ?? [],
                        from: route)
                }
            case .pointer(let head, let tail, nil, let button, _, let modifiers, let windows, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in
                    try .pointer(
                        at: head, button: button ?? .left, through: tail ?? [], modifiers: modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), windows: windows ?? [], from: route)
                }
            case .press(let ref, let name, let value, let range, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in
                    let action = name.map(NSAccessibility.Action.init(rawValue:)) ?? .press
                    let step: Self =
                        switch (action, value, range) {
                        case (.raise, _, _): try .press(ref.binding, action: action, from: route)
                        case (_, .some(.text(let text)), let range?): try .replace(range, in: ref.binding, with: text, from: route)
                        case (_, _?, _?): throw .init(.invalidStep(field: .to, rules: [.textRequiredForReplacement]))
                        case (_, nil, let range?): try .select(range, in: ref.binding, from: route)
                        case (_, let value?, nil): .set(ref.binding, to: value, from: route)
                        case (_, nil, nil): try .press(ref.binding, action: action, from: route)
                        }
                    return ref.scope(step)
                }
            case .hold(let modifiers, let hold): try Self.decoded(at: at) { () throws(AutomationError) in try .hold(modifiers, for: hold.duration) }
            }
    }

    private static func decoded(at codingPath: [any CodingKey], _ build: () throws(AutomationError) -> Self) throws(DecodingError) -> Self {
        try Result(catching: build).mapError { (failure: AutomationError) -> DecodingError in
            failure.reason[case: \.invalidStep].map { field, rules in field.refusal(rules.map(\.description).joined(separator: "; "), at: codingPath) }
                ?? .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: failure.localizedDescription, underlyingError: failure))
        }.get()
    }

    // --- [RULES]

    private static func checked(_ range: TextRange) throws(AutomationError) -> TextRange {
        switch range {
        case .characters(let span) where span.lowerBound < 0: throw .init(.invalidStep(field: .range, rules: [.negativeRangeStart]))
        case .characters, .text: range
        }
    }

    private static func input(
        _ contact: Input.Contact, modifiers held: Set<Modifier>, pacing: Pacing, path: [PointerTarget] = [], focus: Int? = nil, windows: [CGWindowID] = []
    ) throws(AutomationError) -> Action {
        let schedule = Input.Schedule(count: pacing.count, every: pacing.every, jitter: pacing.jitter)
        let edges = pacing.edge.map { edge in [edge] } ?? everyEdge
        let keyed = pacing.edge != nil || pacing.hold > .zero || !held.isDisjoint(with: [.command, .control])
        let typed = contact.text.flatMap { text in keyed && text.count == 1 ? text.first : nil }.map { character in Input.Contact.key(Key(character)) } ?? contact
        let longest = Int(Input.replyLimit / .milliseconds(1))
        let durations = Duration.zero...Input.replyLimit
        let every = schedule.every ?? .zero
        let boundedHold = min(max(pacing.hold, .zero), Input.replyLimit)
        let spacing = boundedHold + min(max(schedule.jitter, .zero), Input.replyLimit)
        let run = min(max(every, .zero), Input.replyLimit) * (min(max(schedule.count, 1), longest) - 1) + boundedHold
        let multi = (typed.text?.count ?? 0) > 1
        let samples = path.compactMap { target in target[case: \.point] }
        let penned = samples.count(where: { sample in sample.pressure != nil || sample.tilt != nil })
        let plane = Double(Int32.max)
        let reach = typed.wheel.map { wheel in wheel.by.x.isFinite && wheel.by.y.isFinite ? max(wheel.by.x.magnitude, wheel.by.y.magnitude).rounded() : .infinity }
        let rules: [(broken: Bool, key: Field, rule: Rule)] = [
            (!durations.contains(pacing.hold), .hold, .durationOutOfRange(field: .hold, value: pacing.hold, allowed: durations)),
            (!durations.contains(every), .every, .durationOutOfRange(field: .every, value: every, allowed: durations)),
            (!durations.contains(schedule.jitter), .jitter, .durationOutOfRange(field: .jitter, value: schedule.jitter, allowed: durations)),
            (!(1...longest).contains(schedule.count), .count, .countOutOfRange(schedule.count, allowed: 1...longest)),
            (run > Input.replyLimit, .every, .exceedsReplyDeadline(duration: run, limit: Input.replyLimit)),
            ((schedule.every ?? spacing) < spacing, .every, .intervalShorterThanHoldAndJitter(every: schedule.every ?? spacing, minimum: spacing)),
            (schedule.every == nil && schedule.jitter > .zero, .jitter, .jitterRequiresInterval(schedule.jitter)), (typed == .text(""), .text, .emptyText),
            (multi && !held.isDisjoint(with: [.command, .control]), .modifiers, .multiCharacterShortcutModifiers), (multi && edges != everyEdge, .edge, .multiCharacterSingleEdge),
            (multi && pacing.hold > .zero, .hold, .multiCharacterHold), (typed == .modifiers && held.isEmpty, .modifiers, .emptyHoldModifiers),
            (path.count > 1 && (reach != nil || schedule.count > 1), .path, .pathIncompatibleWithScrollOrRepeat(pointCount: path.count)),
            (samples.contains { sample in !(-plane...plane).contains(sample.at.x) || !(-plane...plane).contains(sample.at.y) }, .pointer, .coordinatesOutOfRange(limit: Int32.max)),
            (reach.map { reach in !(1..<plane).contains(reach) } == true, .by, .wheelDeltaOutOfRange(reach ?? 0, limit: Int32.max)),
            (penned > 0 && typed != .button(.left), .button, .penRequiresLeftButton), (penned > 0 && penned < path.count, .path, .incompletePenPath),
            (
                samples.contains { sample in !(0...1).contains(sample.pressure ?? 0) || !(-1...1).contains(sample.tilt?.x ?? 0) || !(-1...1).contains(sample.tilt?.y ?? 0) }, .pointer,
                .penMetricsOutOfRange
            )
        ]
        let refused = rules.filter(\.broken)
        return switch refused.first {
        case let first?: throw .init(.invalidStep(field: first.key, rules: refused.map(\.rule)))
        case nil: .input(contact: typed, path: path, focus: focus, hold: pacing.hold, modifiers: held, schedule: schedule, edges: edges, windows: windows)
        }
    }
}
