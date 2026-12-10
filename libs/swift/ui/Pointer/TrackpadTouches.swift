public import AppKit
internal import Appearance
public import CoreGraphics
internal import Foundation
public import SwiftUI
internal import Synchronization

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
        id: Int,
        normalizedPosition: CGPoint,
        deviceSize: CGSize,
        deviceID: Int? = nil,
        isBegan: Bool = false,
        isTouching: Bool = true,
        isResting: Bool = false,
        isEndedOrCancelled: Bool = false,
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

    public init(
        id: Int,
        normalizedPosition: CGPoint,
        position: CGPoint,
        isBegan: Bool,
    ) {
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

    public var centroidDisplacement: CGFloat {
        hypot(centroid.x - origin.x, centroid.y - origin.y)
    }

    public init(
        deviceSize: CGSize,
        contacts: [TrackpadContact],
        centroid: CGPoint,
        origin: CGPoint,
        deviceID: Int? = nil,
    ) {
        self.deviceID = deviceID
        self.deviceSize = deviceSize
        self.contacts = contacts
        self.centroid = centroid
        self.origin = origin
    }
}

public struct TrackpadTouchReducer: Equatable, Sendable {
    public private(set) var current: TrackpadFrame?

    public init(current: TrackpadFrame? = nil) {
        self.current = current
    }

    @discardableResult
    public mutating func receive(_ touches: [TrackpadTouchInput]) -> TrackpadFrame? {
        let activeIDs = Set(current?.contacts.map(\.id) ?? [])
        let endedObservation = touches.contains { touch in touch.isEndedOrCancelled && activeIDs.contains(touch.id) }
        let eligible = touches.filter { touch in
            !touch.isEndedOrCancelled && !touch.isResting && touch.isTouching
                && touch.deviceSize.isPositiveFinite
                && touch.normalizedPosition.isFinite
        }

        let byDevice: [Int?: [TrackpadTouchInput]] = Dictionary(grouping: eligible, by: \.deviceID)
        let selected: (key: Int?, value: [TrackpadTouchInput])? =
            if let current, let matched = byDevice[current.deviceID] {
                (current.deviceID, matched)
            } else {
                byDevice.count == 1 ? byDevice.first : nil
            }

        guard let (deviceID, group) = selected, let size = group.first?.deviceSize else {
            if endedObservation { current = nil }
            return current
        }

        let contacts = group.map { touch in
            TrackpadContact(
                id: touch.id,
                normalizedPosition: touch.normalizedPosition,
                position: CGPoint(x: touch.normalizedPosition.x * size.width, y: touch.normalizedPosition.y * size.height),
                isBegan: touch.isBegan,
            )
        }
        let sum = contacts.reduce(CGPoint.zero) { total, contact in
            CGPoint(x: total.x + contact.position.x, y: total.y + contact.position.y)
        }
        let centroid = CGPoint(x: sum.x / CGFloat(contacts.count), y: sum.y / CGFloat(contacts.count))
        let began = contacts.contains(where: \.isBegan)
        let nextIDs = Set(contacts.map(\.id))
        let origin: CGPoint =
            if let current, !began, deviceID == current.deviceID, size == current.deviceSize, nextIDs == activeIDs {
                current.origin
            } else {
                centroid
            }
        let frame = TrackpadFrame(deviceSize: size, contacts: contacts, centroid: centroid, origin: origin, deviceID: deviceID)
        current = frame
        return frame
    }

    public mutating func reset() {
        current = nil
    }
}

private struct TrackpadIdentity: Hashable {
    let value: any NSObjectProtocol

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.isEqual(rhs.value) }
    func hash(into hasher: inout Hasher) { hasher.combine(value.hash) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class TrackpadTouchView: NSView {
    // --- [STATE]

    public var onFrame: (@MainActor (TrackpadFrame?) -> Void)?
    public var currentFrame: TrackpadFrame? { reducer.current }

    private var reducer = TrackpadTouchReducer()
    private weak var lastEvent: NSEvent?
    private var touchIDs: [TrackpadIdentity: Int] = [:]
    private var deviceIDs: [TrackpadIdentity: Int] = [:]
    private var nextIdentifier = 1
    private nonisolated let continuations = Mutex<[UUID: AsyncStream<TrackpadFrame?>.Continuation]?>([:])

    public override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    isolated deinit {
        finishStreams()
    }

    private func configure() {
        allowedTouchTypes = .indirect
        setAccessibilityElement(false)
    }

    // --- [STREAMS]

    public func frames() -> AsyncStream<TrackpadFrame?> {
        let (stream, continuation) = AsyncStream<TrackpadFrame?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.yield(reducer.current)
        continuation.onTermination = { [weak self] _ in
            self?.continuations.withLock { held in
                _ = held?.removeValue(forKey: id)
            }
        }
        let isOpen = continuations.withLock { held in
            held?[id] = continuation
            return held != nil
        }
        if !isOpen { continuation.finish() }
        return stream
    }

    // --- [LIFECYCLE]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        clearContacts()
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidHide() {
        clearContacts()
        super.viewDidHide()
    }

    // --- [EVENTS]

    public override func touchesBegan(with event: NSEvent) { updateContacts(with: event) }
    public override func touchesMoved(with event: NSEvent) { updateContacts(with: event) }
    public override func touchesEnded(with event: NSEvent) { updateContacts(with: event) }
    public override func touchesCancelled(with event: NSEvent) { updateContacts(with: event) }

    public func clearContacts() {
        lastEvent = nil
        touchIDs.removeAll()
        guard reducer.current != nil else { return }
        reducer.reset()
        publish(nil)
    }

    private func updateContacts(with event: NSEvent) {
        guard event !== lastEvent, !isHiddenOrHasHiddenAncestor, event.type == .gesture,
            let window = unsafe self.window, event.window === window
        else { return }
        lastEvent = event
        let previous = reducer.current
        let indirectTouches = event.touches(matching: .any, in: self).filter { touch in touch.type == .indirect }
        let inputs = indirectTouches.map { touch in
            makeInput(for: touch)
        }
        let next = reducer.receive(inputs)
        if next != previous { publish(next) }
    }

    private func makeInput(for touch: NSTouch) -> TrackpadTouchInput {
        let identity = TrackpadIdentity(value: touch.identity)
        let touchID = internID(for: identity, in: &touchIDs)
        let deviceID = (touch.device as? any NSObjectProtocol).map { device in
            internID(for: TrackpadIdentity(value: device), in: &deviceIDs)
        }
        let isEnded = !touch.phase.isDisjoint(with: [.ended, .cancelled])
        if isEnded { touchIDs.removeValue(forKey: identity) }
        return TrackpadTouchInput(
            id: touchID,
            normalizedPosition: touch.normalizedPosition,
            deviceSize: touch.deviceSize,
            deviceID: deviceID,
            isBegan: touch.phase.contains(.began),
            isTouching: !touch.phase.isDisjoint(with: .touching),
            isResting: touch.isResting,
            isEndedOrCancelled: isEnded,
        )
    }

    private func internID(for identity: TrackpadIdentity, in table: inout [TrackpadIdentity: Int]) -> Int {
        if let existing = table[identity] { return existing }
        let assigned = nextIdentifier
        nextIdentifier &+= 1
        table[identity] = assigned
        return assigned
    }

    private func publish(_ frame: TrackpadFrame?) {
        onFrame?(frame)
        let active = continuations.withLock { held in held.map { table in Array(table.values) } ?? [] }
        for continuation in active {
            continuation.yield(frame)
        }
    }

    private func finishStreams() {
        let ending = continuations.withLock { held in held.take() } ?? [:]
        for continuation in ending.values {
            continuation.finish()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onTrackpadTouches(
        perform: @escaping @MainActor (TrackpadFrame?) -> Void
    ) -> some View {
        overlay {
            TrackpadTouchRepresentable(onFrame: perform)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct TrackpadTouchOverlay: View {
    public let frame: TrackpadFrame?
    public let activationDistance: CGFloat?

    @Environment(\.theme) private var theme

    public init(frame: TrackpadFrame?, activationDistance: CGFloat? = nil) {
        self.frame = frame
        self.activationDistance = activationDistance
    }

    public var body: some View {
        let accent = theme.colors.accent
        let foreground = theme.colors.primary
        Canvas { context, size in
            guard let frame else { return }
            let scale = min(size.width / frame.deviceSize.width, size.height / frame.deviceSize.height)
            guard scale.isFinite, scale > 0 else { return }
            let transform = CGAffineTransform(
                a: scale,
                b: 0,
                c: 0,
                d: scale,
                tx: size.width / 2 - frame.deviceSize.width * scale / 2,
                ty: size.height / 2 - frame.deviceSize.height * scale / 2,
            )
            let centroid = frame.centroid.applying(transform)
            let origin = frame.origin.applying(transform)
            if let activationDistance, case let radius = activationDistance * scale, radius.isFinite, radius > 0 {
                let reached = frame.centroidDisplacement >= activationDistance
                let ring = Path(ellipseIn: CGRect(x: origin.x - radius, y: origin.y - radius, width: 2 * radius, height: 2 * radius))
                context.stroke(ring, with: .style(reached ? accent : foreground), lineWidth: 1)
            }
            for contact in frame.contacts {
                let point = contact.position.applying(transform)
                context.fill(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)), with: .style(foreground))
            }
            var crosshair = Path()
            crosshair.move(to: CGPoint(x: centroid.x - 8, y: centroid.y))
            crosshair.addLine(to: CGPoint(x: centroid.x + 8, y: centroid.y))
            crosshair.move(to: CGPoint(x: centroid.x, y: centroid.y - 8))
            crosshair.addLine(to: CGPoint(x: centroid.x, y: centroid.y + 8))
            context.stroke(crosshair, with: .style(accent), lineWidth: 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct TrackpadTouchRepresentable: NSViewRepresentable {
    let onFrame: @MainActor (TrackpadFrame?) -> Void

    func makeNSView(context _: Context) -> TrackpadTouchView {
        let view = TrackpadTouchView()
        view.onFrame = onFrame
        return view
    }

    func updateNSView(_ view: TrackpadTouchView, context _: Context) {
        view.onFrame = onFrame
    }

    static func dismantleNSView(_ view: TrackpadTouchView, coordinator _: Void) {
        view.clearContacts()
        view.onFrame = nil
    }
}
