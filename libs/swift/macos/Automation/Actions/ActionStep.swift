public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import CasePaths
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
public import Keyboard
internal import MemberwiseInit
public import Pointer
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowLayoutAction: Sendable {
    case place(WindowPlacement)
    case undo
    case redo
    case cycle(id: String, placements: [WindowPlacement], transition: CycleTransition)
    case stash(WindowPlacement, display: Display, edge: Direction, peek: Double)
    case peek
    case reveal
    case restore(display: Display? = nil)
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

    @MemberwiseInit(.public) public struct InputTiming: Equatable, Sendable {
        public static let standard = Self()

        public var replyLimit: Duration = .seconds(120)
        public var maximumCadence: Duration = .milliseconds(80)
        public var textStrokeSpacing: Duration = .milliseconds(1)
        public var dragStepPoints: Double = 24
        public var dragStepRange: ClosedRange<Int> = 3...12
        public var settle: Duration = .milliseconds(250)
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

    public init() {}

    var frameWrite: FrameWritePolicy { FrameWritePolicy(readBackTolerance: frameTolerance) }
}

public struct ActionStep: Decodable, Sendable, CustomStringConvertible {
    enum Action: Sendable {
        case arrange(WindowLayoutAction, motion: WindowMotion)
        case press(NSAccessibility.Action)
        case set(AttributeScalar)
        case copy(Pasteboard.Content)
        case select(TextRange)
        case replace(TextRange, with: String)
        case input(Input<PointerTarget>, windows: [CGWindowID] = [])
    }

    public enum Edge: String, CaseIterable, Decodable, Hashable, Sendable {
        case down
        case up
    }

    @MemberwiseInit(.public) public struct Sample: Hashable, Sendable, CustomStringConvertible {
        public let at: SIMD2<Double>
        public var pressure: Double? = nil
        public var tilt: SIMD2<Double>? = nil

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
        static let replyLimit = ActionPolicy.InputTiming.standard.replyLimit

        let hold: Duration
        let count: Int
        let every: Duration?
        let jitter: Duration
        let edge: Edge?

        public init(hold: Duration = .zero, count: Int = 1, every: Duration? = nil, jitter: Duration = .zero, edge: Edge? = nil) {
            (self.hold, self.count, self.every, self.jitter, self.edge) = (hold, count, every, jitter, edge)
        }

        var edges: Set<Edge> { edge.map { edge in [edge] } ?? Set(Edge.allCases) }

        var isSinglePress: Bool { edge == nil && count == 1 && hold == .zero }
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

        public init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            self =
                switch try value.decodeIfMatching(Int.self).flatMap(MouseButton.init(rawValue:)).map(Self.mouse) ?? value.decodeIfMatching(String.self).flatMap(Self.init(rawValue:)) {
                case let button?: button
                case nil: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected left, right, middle, none, or a native button index")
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

        var contact: InputContact {
            get throws(AutomationError) {
                switch self {
                case .hover: .hover
                case .mouse(let button):
                    switch CGMouseButton(rawValue: UInt32(button.rawValue)) {
                    case let mouse?: .button(mouse)
                    case nil: throw .invalidValue(.number(Double(button.rawValue)))
                    }
                }
            }
        }
    }

    @CasePathable @dynamicMemberLookup public enum PointerTarget: Decodable, Hashable, Sendable {
        case element(ElementReference)
        case point(Sample)

        public init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            self =
                switch try value.decodeIfMatching(ElementReference.self) {
                case let reference?: .element(reference)
                case nil:
                    switch try value.decode([Double].self) {
                    case let numbers where [2, 3, 5].contains(numbers.count):
                        .point(Sample(at: SIMD2(numbers[0], numbers[1]), pressure: numbers.dropFirst(2).first, tilt: numbers.count == 5 ? SIMD2(numbers[3], numbers[4]) : nil))
                    case let numbers: throw DecodingError.dataCorruptedError(in: value, debugDescription: "\(numbers) is not a ref or [x, y, pressure?, tiltX?, tiltY?]")
                    }
                }
        }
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
                    switch try value.decode(Control.TextRange.self) {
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

    public enum WindowMotion: Sendable {
        case immediate
        case animated
    }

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

    @CasePathable @dynamicMemberLookup enum ReadBack: Sendable {
        case posting
        case change
        case pixels
        case value(attribute: NSAccessibility.Attribute, before: AttributeScalar?, after: AttributeScalar, masked: Bool = false)
        case position(before: [Double])

        init(of input: Input<some Hashable & Sendable>, observing: Set<ActionPolicy.Observation> = []) {
            self =
                switch input.contact {
                case .button, .key, .text, .wheel: input.pacing.edge == nil ? .change : .posting
                case .hover where observing.contains(.pixels): .pixels
                case .hover, .modifiers: .posting
                }
        }
    }

    struct PressExpectation: Sendable {
        let checkMark: Bool
        let beforeMark: String?
        let beforeValue: AttributeScalar?
    }

    @CasePathable @dynamicMemberLookup enum ExecutionPlan: Sendable {
        case proven(StepOutcome.Proof)
        case answered(ReadBack)
        case pressing(element: AXUIElement, action: NSAccessibility.Action, readBack: ReadBack?, expectation: PressExpectation)
        case posting(route: InputRoute, inputs: [Input<Sample>], readBack: ReadBack)
        case opening(action: NSAccessibility.Action)
    }

    struct Planned: Sendable {
        var window: CGWindowID?
        let plan: ExecutionPlan
        var tried: [StepOutcome.Attempt] = []
        var focus: ElementReference?
        var frame: CGRect?
        var restored: AutomationError?

        consuming func with(_ edit: (inout Self) -> Void) -> Self {
            edit(&self)
            return self
        }

        func reading(_ readBack: ReadBack, after earlier: [StepOutcome.Attempt]) -> Self? {
            switch plan {
            case .posting(let route, let inputs, _):
                Self(window: window, plan: .posting(route: route, inputs: inputs, readBack: readBack), tried: earlier + tried, focus: focus, frame: frame, restored: restored)
            case .pressing(let element, let action, _, let expectation):
                Self(
                    window: window, plan: .pressing(element: element, action: action, readBack: readBack, expectation: expectation), tried: earlier + tried, focus: focus, frame: frame,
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

    fileprivate enum WireValue: Decodable {
        case content(Pasteboard.Content)
        case scalar(AttributeScalar)

        init(from decoder: any Decoder) throws(any Error) {
            let value = try decoder.singleValueContainer()
            self = try value.decodeIfMatching(Pasteboard.Content.self).map(Self.content) ?? .scalar(value.decode(AttributeScalar.self))
        }
    }

    @TaggedDecodable fileprivate enum Wire {
        case key(
            key: Key?, text: String?, at: ElementReference?, modifiers: Set<Modifier>?, hold: ActionStep.Milliseconds?, count: Int?, every: ActionStep.Milliseconds?, jitter: ActionStep.Milliseconds?,
            edge: ActionStep.Edge?, from: InputRoute.Kind?)
        case pointer(
            pointer: ActionStep.PointerTarget, path: [ActionStep.PointerTarget]?, by: SIMD2<Double>?, button: ActionStep.Button?, unit: ActionStep.ScrollUnit?, modifiers: Set<Modifier>?,
            windows: [CGWindowID]?, hold: ActionStep.Milliseconds?, count: Int?, every: ActionStep.Milliseconds?, jitter: ActionStep.Milliseconds?, edge: ActionStep.Edge?, from: InputRoute.Kind?)
        case press(at: ElementReference, action: String?, to: ActionStep.WireValue?, range: ActionStep.TextRange?, from: InputRoute.Kind?)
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

        init(from decoder: any Decoder) throws(any Error) { duration = .milliseconds(try decoder.decode(within: 0...Pacing.replyLimit / .milliseconds(1))) }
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

    let action: Action
    let target: ElementReference?
    let from: InputRoute.Kind?

    init(_ action: Action, on target: ElementReference? = nil, from: InputRoute.Kind? = nil) { (self.action, self.target, self.from) = (action, target, from) }

    var aimed: ElementReference? {
        switch action {
        case .input(let input, _): target ?? input.path.first?.element
        case .arrange, .press, .set, .copy, .select, .replace: target
        }
    }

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

    // --- [ELEMENTS]

    public static func arrange(_ arrangement: WindowLayoutAction, at target: ElementReference, motion: WindowMotion = .immediate) -> Self {
        Self(.arrange(arrangement, motion: motion), on: target, from: .accessibility)
    }

    public static func press(_ target: ElementReference, action: NSAccessibility.Action = .press, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        switch action {
        case .raise: throw .invalidStep(field: .action, rules: [.disallowedAction(.raise)])
        case let action: Self(.press(action), on: target, from: route)
        }
    }

    public static func set(_ target: ElementReference, to value: AttributeScalar, from route: InputRoute.Kind? = nil) -> Self { Self(.set(value), on: target, from: route) }

    public static func copy(_ content: Pasteboard.Content, to target: ElementReference) -> Self { Self(.copy(content), on: target) }

    public static func select(_ range: TextRange, in target: ElementReference, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(.select(try range.checked()), on: target, from: route)
    }

    public static func replace(_ range: TextRange, in target: ElementReference, with text: String, from route: InputRoute.Kind? = nil) throws(AutomationError) -> Self {
        Self(.replace(try range.checked(), with: text), on: target, from: route)
    }

    // --- [INPUT]

    public static func key(
        _ key: Key, _ modifiers: Set<Modifier> = [], pacing: Pacing = .once, into target: ElementReference? = nil, from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { Self(.input(try Input<PointerTarget>(.key(key), modifiers: modifiers, pacing: pacing).checked()), on: target, from: route) }

    public static func type(
        _ text: String, _ modifiers: Set<Modifier> = [], pacing: Pacing = .once, into target: ElementReference? = nil, from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { Self(.input(try Input<PointerTarget>(.text(text), modifiers: modifiers, pacing: pacing).checked()), on: target, from: route) }

    public static func pointer(
        at target: PointerTarget, button: Button = .left, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once, windows: [CGWindowID] = [],
        from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self { Self(.input(try Input<PointerTarget>(button.contact, along: [target] + path, modifiers: modifiers, pacing: pacing).checked(), windows: windows), from: route) }

    public static func scroll(
        by distance: SIMD2<Double>, at target: PointerTarget, unit: CGScrollEventUnit = .pixel, through path: [PointerTarget] = [], modifiers: Set<Modifier> = [], pacing: Pacing = .once,
        windows: [CGWindowID] = [], from route: InputRoute.Kind? = nil
    ) throws(AutomationError) -> Self {
        Self(.input(try Input<PointerTarget>(.wheel(by: distance, unit: unit), along: [target] + path, modifiers: modifiers, pacing: pacing).checked(), windows: windows), from: route)
    }

    public static func hold(_ modifiers: Set<Modifier>, for duration: Duration) throws(AutomationError) -> Self {
        Self(.input(try Input<PointerTarget>(.modifiers, modifiers: modifiers, pacing: Pacing(hold: duration)).checked()))
    }

    // --- [DECODING]

    public init(from decoder: any Decoder) throws(any Error) {
        let at = decoder.codingPath
        let paced = { (hold: Milliseconds?, count: Int?, every: Milliseconds?, jitter: Milliseconds?, edge: Edge?) in
            Pacing(hold: hold?.duration ?? .zero, count: count ?? 1, every: every?.duration, jitter: jitter?.duration ?? .zero, edge: edge)
        }
        self =
            switch try Wire(from: decoder) {
            case .key(_?, _?, _, _, _, _, _, _, _, _): throw Field.text.refusal("key and text cannot both be set", at: at)
            case .key(nil, nil, _, _, _, _, _, _, _, _): throw DecodingError.keyNotFound(Field.key, DecodingError.Context(codingPath: at, debugDescription: "No value associated with key key"))
            case .key(let key?, nil, let target, let modifiers, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in try .key(key, modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), into: target, from: route) }
            case .key(nil, let text?, let target, let modifiers, let hold, let count, let every, let jitter, let edge, let route):
                try Self.decoded(at: at) { () throws(AutomationError) in try .type(text, modifiers ?? [], pacing: paced(hold, count, every, jitter, edge), into: target, from: route) }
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
            case .press(let target, let name, let value, let range, let route):
                try Self.decoded(at: at) { () throws(AutomationError) -> Self in
                    let action = name.map(NSAccessibility.Action.init(rawValue:)) ?? .press
                    return switch (action, value, range) {
                    case (.raise, _, _), (_, nil, nil): try .press(target, action: action, from: route)
                    case (_, .scalar(.text(let text))?, let range?): try .replace(range, in: target, with: text, from: route)
                    case (_, _?, _?): throw .invalidStep(field: .to, rules: [.textRequiredForReplacement])
                    case (_, nil, let range?): try .select(range, in: target, from: route)
                    case (_, .scalar(let value)?, nil): .set(target, to: value, from: route)
                    case (_, .content(let content)?, nil): .copy(content, to: target)
                    }
                }
            case .hold(let modifiers, let hold): try Self.decoded(at: at) { () throws(AutomationError) in try .hold(modifiers, for: hold.duration) }
            }
    }

    private static func decoded(at codingPath: [any CodingKey], _ build: () throws(AutomationError) -> Self) throws(DecodingError) -> Self {
        try Result(catching: build).mapError { (failure: AutomationError) -> DecodingError in
            failure[case: \.invalidStep].map { field, rules in field.refusal(rules.map(\.description).joined(separator: "; "), at: codingPath) }
                ?? .dataCorrupted(DecodingError.Context(codingPath: codingPath, debugDescription: failure.localizedDescription, underlyingError: failure))
        }.get()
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

extension Input<ActionStep.PointerTarget> {
    fileprivate func checked() throws(AutomationError) -> Self {
        let limit = ActionStep.Pacing.replyLimit
        let keyed = pacing.edge != nil || pacing.hold > .zero || !modifiers.isDisjoint(with: [.command, .control])
        let typed = contact.text.flatMap { text in keyed && text.count == 1 ? text.first : nil }.map { character in InputContact.key(Key(character)) } ?? contact
        let longest = Int(limit / .milliseconds(1))
        let durations = Duration.zero...limit
        let every = pacing.every ?? .zero
        let boundedHold = min(max(pacing.hold, .zero), limit)
        let spacing = boundedHold + min(max(pacing.jitter, .zero), limit)
        let run = min(max(every, .zero), limit) * (min(max(pacing.count, 1), longest) - 1) + boundedHold
        let multi = (typed.text?.count ?? 0) > 1
        let samples: [ActionStep.Sample] = path.compactMap { target in target.point }
        let penned = samples.count(where: { sample in sample.pressure != nil || sample.tilt != nil })
        let plane = Double(Int32.max)
        let reach = typed.wheel.map { wheel in wheel.by.x.isFinite && wheel.by.y.isFinite ? max(wheel.by.x.magnitude, wheel.by.y.magnitude).rounded() : .infinity }
        let offPlane = samples.contains { sample in !(-plane...plane).contains(sample.at.x) || !(-plane...plane).contains(sample.at.y) }
        let offPen = samples.contains { sample in !(0...1).contains(sample.pressure ?? 0) || !(-1...1).contains(sample.tilt?.x ?? 0) || !(-1...1).contains(sample.tilt?.y ?? 0) }
        let timed: [(broken: Bool, key: ActionStep.Field, rule: ActionStep.Rule)] = [
            (!durations.contains(pacing.hold), .hold, .durationOutOfRange(field: .hold, value: pacing.hold, allowed: durations)),
            (!durations.contains(every), .every, .durationOutOfRange(field: .every, value: every, allowed: durations)),
            (!durations.contains(pacing.jitter), .jitter, .durationOutOfRange(field: .jitter, value: pacing.jitter, allowed: durations)),
            (!(1...longest).contains(pacing.count), .count, .countOutOfRange(pacing.count, allowed: 1...longest)), (run > limit, .every, .exceedsReplyDeadline(duration: run, limit: limit)),
            ((pacing.every ?? spacing) < spacing, .every, .intervalShorterThanHoldAndJitter(every: pacing.every ?? spacing, minimum: spacing)),
            (pacing.every == nil && pacing.jitter > .zero, .jitter, .jitterRequiresInterval(pacing.jitter))
        ]
        let written: [(broken: Bool, key: ActionStep.Field, rule: ActionStep.Rule)] = [
            (typed == .text(""), .text, .emptyText), (multi && !modifiers.isDisjoint(with: [.command, .control]), .modifiers, .multiCharacterShortcutModifiers),
            (multi && pacing.edge != nil, .edge, .multiCharacterSingleEdge), (multi && pacing.hold > .zero, .hold, .multiCharacterHold),
            (typed == .modifiers && modifiers.isEmpty, .modifiers, .emptyHoldModifiers)
        ]
        let pointed: [(broken: Bool, key: ActionStep.Field, rule: ActionStep.Rule)] = [
            (path.count > 1 && (reach != nil || pacing.count > 1), .path, .pathIncompatibleWithScrollOrRepeat(pointCount: path.count)), (offPlane, .pointer, .coordinatesOutOfRange(limit: Int32.max)),
            (reach.map { reach in !(1..<plane).contains(reach) } == true, .by, .wheelDeltaOutOfRange(reach ?? 0, limit: Int32.max)),
            (penned > 0 && typed != .button(.left), .button, .penRequiresLeftButton), (penned > 0 && penned < path.count, .path, .incompletePenPath), (offPen, .pointer, .penMetricsOutOfRange)
        ]
        let refused = (timed + written + pointed).filter(\.broken)
        return switch refused.first {
        case let first?: throw .invalidStep(field: first.key, rules: refused.map(\.rule))
        case nil: Self(typed, along: path, modifiers: modifiers, pacing: pacing)
        }
    }
}
