public import AppKit
internal import Concurrency
public import CoreGraphics
internal import Desktop
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct TrackpadTouchInput: Equatable, Sendable {
    public let id: Int
    public let deviceID: Int?
    public let normalizedPosition: CGPoint
    public let deviceSize: CGSize
    public let isBegan: Bool
    public let isTouching: Bool
    public let isResting: Bool
    public let isEndedOrCancelled: Bool

    public init(
        id: Int, normalizedPosition: CGPoint, deviceSize: CGSize, deviceID: Int? = nil, isBegan: Bool = false, isTouching: Bool = true, isResting: Bool = false, isEndedOrCancelled: Bool = false
    ) {
        self.id = id
        self.deviceID = deviceID
        self.normalizedPosition = normalizedPosition
        self.deviceSize = deviceSize
        self.isBegan = isBegan
        self.isTouching = isTouching
        self.isResting = isResting
        self.isEndedOrCancelled = isEndedOrCancelled
    }
}

public struct TrackpadContact: Equatable, Sendable {
    public let id: Int
    public let normalizedPosition: CGPoint
    public let position: CGPoint
    public let isBegan: Bool

    public init(id: Int, normalizedPosition: CGPoint, position: CGPoint, isBegan: Bool) {
        self.id = id
        self.normalizedPosition = normalizedPosition
        self.position = position
        self.isBegan = isBegan
    }
}

public struct TrackpadFrame: Equatable, Sendable {
    public let deviceID: Int?
    public let deviceSize: CGSize
    public let contacts: [TrackpadContact]
    public let centroid: CGPoint
    public let origin: CGPoint

    public var centroidDisplacement: CGFloat { hypot(centroid.x - origin.x, centroid.y - origin.y) }

    public init(deviceSize: CGSize, contacts: [TrackpadContact], centroid: CGPoint, origin: CGPoint, deviceID: Int? = nil) {
        self.deviceID = deviceID
        self.deviceSize = deviceSize
        self.contacts = contacts
        self.centroid = centroid
        self.origin = origin
    }
}

public struct TrackpadTouchReducer: Equatable, Sendable {
    public private(set) var current: TrackpadFrame?

    public init(current: TrackpadFrame? = nil) { self.current = current }

    @discardableResult public mutating func receive(_ touches: [TrackpadTouchInput]) -> TrackpadFrame? {
        current = evaluating(touches)
        return current
    }

    public func evaluating(_ touches: [TrackpadTouchInput]) -> TrackpadFrame? {
        let eligible = touches.lazy.filter { touch in !touch.isEndedOrCancelled && !touch.isResting && touch.isTouching && touch.deviceSize.isPositiveFinite && touch.normalizedPosition.isFinite }
        switch current {
        case let current?:
            let selected = eligible.filter { touch in touch.deviceID == current.deviceID }
            return frame(for: selected) ?? (touches.contains { touch in touch.deviceID == current.deviceID } ? nil : current)
        case nil:
            switch eligible.first {
            case let first? where eligible.allSatisfy({ $0.deviceID == first.deviceID }) && eligible.contains(where: \.isBegan): return frame(for: eligible)
            default: return nil
            }
        }
    }

    private func frame(for touches: some Collection<TrackpadTouchInput>) -> TrackpadFrame? {
        touches.first.map { first in
            let size = first.deviceSize
            let contacts = touches.sorted { first, second in first.id < second.id }.map { touch in
                TrackpadContact(
                    id: touch.id, normalizedPosition: touch.normalizedPosition, position: CGPoint(x: touch.normalizedPosition.x * size.width, y: touch.normalizedPosition.y * size.height),
                    isBegan: touch.isBegan)
            }
            let count = CGFloat(contacts.count)
            let centroid = contacts.reduce(CGPoint.zero) { center, contact in CGPoint(x: center.x + contact.position.x / count, y: center.y + contact.position.y / count) }
            let origin =
                current.flatMap { frame in
                    !contacts.contains(where: \.isBegan) && first.deviceID == frame.deviceID && size == frame.deviceSize
                        && contacts.elementsEqual(frame.contacts, by: { previous, next in previous.id == next.id }) ? frame.origin : nil
                } ?? centroid
            return TrackpadFrame(deviceSize: size, contacts: contacts, centroid: centroid, origin: origin, deviceID: first.deviceID)
        }
    }

    public mutating func reset() { current = nil }
}

public enum TrackpadTermination: Equatable, Sendable {
    case ended(TrackpadFrame)
    case cancelled(TrackpadFrame)
}

private struct TrackpadIdentity: Hashable {
    let value: any NSObjectProtocol

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.isEqual(rhs.value) }
    func hash(into hasher: inout Hasher) { hasher.combine(value.hash) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class TrackpadContacts {
    // --- [STATE]

    var onFrame: (@MainActor (TrackpadFrame?) -> Void)?
    var onTermination: (@MainActor (TrackpadTermination) -> Void)?
    var currentFrame: TrackpadFrame? { reducer.current }
    var isEnabled = true { didSet { observe(window) } }

    private var reducer = TrackpadTouchReducer()
    private weak var lastEvent: NSEvent?
    private var touchIDs: [TrackpadIdentity: Int] = [:]
    private var deviceIDs: [TrackpadIdentity: Int] = [:]
    private var nextIdentifier = 1
    private let frames = Broadcast<TrackpadFrame?>()
    private let terminations = Broadcast<TrackpadTermination>()
    private weak var window: NSWindow?
    private var observation: WindowObservation?

    // --- [LIFECYCLE]

    func observe(_ window: NSWindow?) {
        self.window = window
        switch (isEnabled ? window : nil, observation) {
        case (let window?, nil): observation = WindowObservation(for: window, onInterruption: { [weak self] _ in self?.cancel() })
        case (nil, .some):
            observation = nil
            cancel()
        case (.some, .some), (nil, nil): break
        }
    }

    func detach(unless destination: NSWindow? = nil) {
        switch window {
        case let current? where current === destination: break
        default:
            deviceIDs.removeAll()
            observe(nil)
        }
    }

    func snapshots() -> AsyncStream<TrackpadFrame?> { frames.stream(initial: [reducer.current], bufferingPolicy: .bufferingNewest(1)) }

    func terminalEvents() -> AsyncStream<TrackpadTermination> { terminations.stream() }

    func cancel() {
        let frame = reducer.current
        lastEvent = nil
        touchIDs.removeAll()
        reducer.reset()
        switch frame {
        case let previous?: publish(nil, termination: .cancelled(previous))
        case nil: break
        }
    }

    // --- [EVENTS]

    func receive(_ event: NSEvent, in view: NSView) {
        switch (observation, event.type, window) {
        case (.some, .gesture, let window?) where event.window === window && (unsafe view.window) === window && !view.isHiddenOrHasHiddenAncestor && event !== lastEvent:
            lastEvent = event
            let previous = reducer.current
            let indirect = event.touches(matching: .any, in: view).filter { $0.type == .indirect }
            let samples = indirect.map { touch in (input: makeInput(for: touch), cancelled: touch.phase.contains(.cancelled)) }
            let next = reducer.receive(samples.map(\.input))
            switch (previous, next) {
            case (let frame?, nil):
                let cancelled = samples.contains { $0.cancelled && $0.input.deviceID == frame.deviceID }
                publish(nil, termination: cancelled ? .cancelled(frame) : .ended(frame))
            case _ where next != previous: publish(next, termination: nil)
            default: break
            }
        default: break
        }
    }

    private func makeInput(for touch: NSTouch) -> TrackpadTouchInput {
        let identity = TrackpadIdentity(value: touch.identity)
        let touchID = internID(for: identity, in: &touchIDs)
        let deviceID = (touch.device as? any NSObjectProtocol).map { device in internID(for: TrackpadIdentity(value: device), in: &deviceIDs) }
        let terminalPhase = touch.phase.intersection([.ended, .cancelled])
        switch terminalPhase {
        case []: break
        default: touchIDs.removeValue(forKey: identity)
        }
        return TrackpadTouchInput(
            id: touchID, normalizedPosition: touch.normalizedPosition, deviceSize: touch.deviceSize, deviceID: deviceID, isBegan: touch.phase.contains(.began),
            isTouching: !touch.phase.isDisjoint(with: .touching), isResting: touch.isResting, isEndedOrCancelled: !terminalPhase.isEmpty)
    }

    private func internID(for identity: TrackpadIdentity, in table: inout [TrackpadIdentity: Int]) -> Int {
        table[identity]
            ?? {
                let assigned = nextIdentifier
                nextIdentifier &+= 1
                table[identity] = assigned
                return assigned
            }()
    }

    private func publish(_ frame: TrackpadFrame?, termination: TrackpadTermination?) {
        switch termination {
        case let event?:
            terminations.yield(event)
            onTermination?(event)
        case nil: break
        }
        frames.yield(frame)
        onFrame?(frame)
    }
}

@MainActor public final class TrackpadTouchView: NSView {
    // --- [CONTACTS]

    private let contacts = TrackpadContacts()

    public var onFrame: (@MainActor (TrackpadFrame?) -> Void)? {
        get { contacts.onFrame }
        set { contacts.onFrame = newValue }
    }

    public var currentFrame: TrackpadFrame? { contacts.currentFrame }

    public func frames() -> AsyncStream<TrackpadFrame?> { contacts.snapshots() }

    public func terminations() -> AsyncStream<TrackpadTermination> { contacts.terminalEvents() }

    public func clearContacts() { contacts.cancel() }

    // --- [LIFECYCLE]

    public override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        allowedTouchTypes = .indirect
        wantsRestingTouches = true
        setAccessibilityElement(false)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        contacts.detach(unless: newWindow)
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        contacts.observe(unsafe window)
    }

    public override func viewDidHide() {
        contacts.cancel()
        super.viewDidHide()
    }

    // --- [EVENTS]

    public override func touchesBegan(with event: NSEvent) { contacts.receive(event, in: self) }
    public override func touchesMoved(with event: NSEvent) { contacts.receive(event, in: self) }
    public override func touchesEnded(with event: NSEvent) { contacts.receive(event, in: self) }
    public override func touchesCancelled(with event: NSEvent) { contacts.receive(event, in: self) }
}

private final class TrackpadHostingView<Content: View>: NSHostingView<Content> {
    // --- [LIFECYCLE]

    let contacts = TrackpadContacts()

    required init(rootView: Content) {
        super.init(rootView: rootView)
        allowedTouchTypes.insert(.indirect)
        wantsRestingTouches = true
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        contacts.detach(unless: newWindow)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        contacts.observe(unsafe window)
    }

    override func viewDidHide() {
        contacts.cancel()
        super.viewDidHide()
    }

    // --- [EVENTS]

    override func touchesBegan(with event: NSEvent) {
        super.touchesBegan(with: event)
        contacts.receive(event, in: self)
    }

    override func touchesMoved(with event: NSEvent) {
        super.touchesMoved(with: event)
        contacts.receive(event, in: self)
    }

    override func touchesEnded(with event: NSEvent) {
        super.touchesEnded(with: event)
        contacts.receive(event, in: self)
    }

    override func touchesCancelled(with event: NSEvent) {
        super.touchesCancelled(with: event)
        contacts.receive(event, in: self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onTrackpadTouches(onTermination: (@MainActor (TrackpadTermination) -> Void)? = nil, perform: @escaping @MainActor (TrackpadFrame?) -> Void) -> some View {
        TrackpadTouchRepresentable(content: self, onFrame: perform, onTermination: onTermination)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct TrackpadTouchRepresentable<Content: View>: NSViewRepresentable {
    struct Root: View {
        let content: Content
        let environment: EnvironmentValues

        var body: some View { content.environment(\.self, environment) }
    }

    let content: Content
    let onFrame: @MainActor (TrackpadFrame?) -> Void
    let onTermination: (@MainActor (TrackpadTermination) -> Void)?

    @Environment(\.suppressesPointerHover) private var isSuppressed

    func makeNSView(context: Context) -> TrackpadHostingView<Root> { TrackpadHostingView(rootView: Root(content: content, environment: context.environment)) }

    func updateNSView(_ view: TrackpadHostingView<Root>, context: Context) {
        view.rootView = Root(content: content, environment: context.environment)
        view.contacts.onFrame = onFrame
        view.contacts.onTermination = onTermination
        view.contacts.isEnabled = context.environment.isEnabled && !isSuppressed
    }

    static func dismantleNSView(_ view: TrackpadHostingView<Root>, coordinator _: Void) {
        view.contacts.detach()
        view.contacts.onFrame = nil
        view.contacts.onTermination = nil
    }
}
