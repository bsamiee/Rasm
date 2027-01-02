internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TrackpadContact: Equatable, Sendable {
    public let id: Int
    public let normalizedPosition: CGPoint
    public let position: CGPoint
    public let isBegan: Bool
}

@MemberwiseInit(.public) public struct TrackpadFrame: Equatable, Sendable {
    public let deviceSize: CGSize
    public let contacts: [TrackpadContact]
    public let centroid: CGPoint
    public let origin: CGPoint
    public var deviceID: Int? = nil

    public var centroidDisplacement: CGFloat { hypot(centroid.x - origin.x, centroid.y - origin.y) }
}

public enum TrackpadTermination: Equatable, Sendable {
    case ended(TrackpadFrame)
    case cancelled(TrackpadFrame)
}

struct TrackpadTouchInput: Equatable, Sendable {
    let id: Int
    let normalizedPosition: CGPoint
    let deviceSize: CGSize
    var deviceID: Int? = nil
    enum Phase: Equatable, Sendable { case began, active, resting, ended, cancelled }
    var phase: Phase = .active
}

struct TrackpadTouchReducer: Equatable, Sendable {
    private(set) var current: TrackpadFrame?

    init(current: TrackpadFrame? = nil) { self.current = current }

    enum Event: Equatable, Sendable {
        case frame(TrackpadFrame)
        case termination(TrackpadTermination)
    }

    @discardableResult mutating func receive(_ touches: [TrackpadTouchInput]) -> [Event] {
        let next = evaluating(touches)
        let previous = exchange(&current, with: next)
        return switch (previous, next) {
        case (let frame?, nil): [.termination(touches.contains { $0.phase == .cancelled && $0.deviceID == frame.deviceID } ? .cancelled(frame) : .ended(frame))]
        case (_, let frame?) where frame != previous: [.frame(frame)]
        case (_, .some), (nil, nil): []
        }
    }

    mutating func cancel() -> [Event] { current.take().map { [.termination(.cancelled($0))] } ?? [] }

    func evaluating(_ touches: [TrackpadTouchInput]) -> TrackpadFrame? {
        let eligible = touches.lazy.filter { touch in (touch.phase == .began || touch.phase == .active) && touch.deviceSize.isPositiveFinite && touch.normalizedPosition.isFinite }
        switch current {
        case let current?:
            let selected = eligible.filter { touch in touch.deviceID == current.deviceID }
            return frame(for: selected) ?? (touches.contains { touch in touch.deviceID == current.deviceID } ? nil : current)
        case nil: return eligible.first.flatMap { first in eligible.allSatisfy { $0.deviceID == first.deviceID } && eligible.contains { $0.phase == .began } ? frame(for: eligible) : nil }
        }
    }

    private func frame(for touches: some Collection<TrackpadTouchInput>) -> TrackpadFrame? {
        touches.first.map { first in
            let size = first.deviceSize
            let contacts = touches.sorted { first, second in first.id < second.id }.map { touch in
                TrackpadContact(
                    id: touch.id, normalizedPosition: touch.normalizedPosition, position: CGPoint(x: touch.normalizedPosition.x * size.width, y: touch.normalizedPosition.y * size.height),
                    isBegan: touch.phase == .began)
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
}

private struct TrackpadIdentity: Hashable {
    let value: any NSObjectProtocol

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.isEqual(rhs.value) }
    func hash(into hasher: inout Hasher) { hasher.combine(value.hash) }
}

private final class TrackpadHostingView<Content: View>: NSHostingView<Content> {
    var onFrame: (@MainActor (TrackpadFrame?) -> Void)?
    var onTermination: (@MainActor (TrackpadTermination) -> Void)?
    var tracksContacts = true { didSet { follow(unsafe window) } }

    private var reducer = TrackpadTouchReducer()
    private weak var lastEvent: NSEvent?
    private var touchIDs: [TrackpadIdentity: Int] = [:]
    private var deviceIDs: [TrackpadIdentity: Int] = [:]
    private var nextIdentifier = 1
    private var observation: WindowObservation?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        allowedTouchTypes.insert(.indirect)
        wantsRestingTouches = true
    }

    required init?(coder _: NSCoder) { nil }

    // --- [WINDOW]

    func follow(_ next: NSWindow?) {
        let target = tracksContacts ? next : nil
        let retained = observation.flatMap { target != nil && $0.observer.window === target ? $0 : nil }
        observation = retained ?? target.map { WindowObservation(for: $0, onInterruption: { [weak self] _ in self?.cancel() }) }
        switch retained {
        case .some: return
        case nil: cancel()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        follow(newWindow === (unsafe window) ? newWindow : nil)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        follow(unsafe window)
    }

    override func viewDidHide() {
        cancel()
        super.viewDidHide()
    }

    // --- [TOUCHES]

    private func receive(_ event: NSEvent) {
        let owner = observation?.observer.window
        let isOwn = event.type == .gesture && event !== lastEvent && owner != nil && event.window === owner && (unsafe window) === owner && !isHiddenOrHasHiddenAncestor
        lastEvent = isOwn ? event : lastEvent
        let touches: [TrackpadTouchInput] = isOwn ? event.touches(matching: .any, in: self).lazy.filter { $0.type == .indirect }.map(makeInput) : []
        reducer.receive(touches).forEach(publish)
    }

    private func cancel() {
        lastEvent = nil
        touchIDs.removeAll()
        reducer.cancel().forEach(publish)
    }

    private func makeInput(for touch: NSTouch) -> TrackpadTouchInput {
        let identity = TrackpadIdentity(value: touch.identity)
        let touchID = internID(for: identity, in: &touchIDs)
        let deviceID = (touch.device as? any NSObjectProtocol).map { device in internID(for: TrackpadIdentity(value: device), in: &deviceIDs) }
        let phase: TrackpadTouchInput.Phase =
            switch touch.phase {
            case .cancelled: .cancelled
            case .ended: .ended
            case _ where touch.isResting: .resting
            case .began: .began
            default: .active
            }
        touchIDs[identity] = phase == .ended || phase == .cancelled ? nil : touchID
        return TrackpadTouchInput(id: touchID, normalizedPosition: touch.normalizedPosition, deviceSize: touch.deviceSize, deviceID: deviceID, phase: phase)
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

    private func publish(_ event: TrackpadTouchReducer.Event) {
        switch event {
        case .frame(let frame): onFrame?(frame)
        case .termination(let termination):
            onTermination?(termination)
            onFrame?(nil)
        }
    }

    override func touchesBegan(with event: NSEvent) {
        super.touchesBegan(with: event)
        receive(event)
    }

    override func touchesMoved(with event: NSEvent) {
        super.touchesMoved(with: event)
        receive(event)
    }

    override func touchesEnded(with event: NSEvent) {
        super.touchesEnded(with: event)
        receive(event)
    }

    override func touchesCancelled(with event: NSEvent) {
        super.touchesCancelled(with: event)
        receive(event)
    }
}

private struct TrackpadTouchRepresentable<Content: View>: NSViewRepresentable {
    let content: Content
    let onFrame: @MainActor (TrackpadFrame?) -> Void
    let onTermination: (@MainActor (TrackpadTermination) -> Void)?

    func makeNSView(context: Context) -> TrackpadHostingView<HostedContent<Content>> { TrackpadHostingView(rootView: HostedContent(content, environment: context.environment)) }

    func updateNSView(_ view: TrackpadHostingView<HostedContent<Content>>, context: Context) {
        view.update(content, environment: context.environment, transaction: context.transaction)
        view.tracksContacts = context.environment.isEnabled
        view.onFrame = onFrame
        view.onTermination = onTermination
    }

    static func dismantleNSView(_ view: TrackpadHostingView<HostedContent<Content>>, coordinator _: Void) {
        view.follow(nil)
        view.onFrame = nil
        view.onTermination = nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onTrackpadTouches(onTermination: (@MainActor (TrackpadTermination) -> Void)? = nil, perform: @escaping @MainActor (TrackpadFrame?) -> Void) -> some View {
        TrackpadTouchRepresentable(content: self, onFrame: perform, onTermination: onTermination)
    }
}
