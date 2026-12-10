public import AppKit
import CoreGraphics
public import Foundation
import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelPhase: OptionSet, Hashable, Sendable {
    public static let began = Self(rawValue: 1 << 0)
    public static let stationary = Self(rawValue: 1 << 1)
    public static let changed = Self(rawValue: 1 << 2)
    public static let ended = Self(rawValue: 1 << 3)
    public static let cancelled = Self(rawValue: 1 << 4)
    public static let mayBegin = Self(rawValue: 1 << 5)

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public init(appKitPhase phase: NSEvent.Phase) {
        let flags: [(NSEvent.Phase, Self)] = [
            (.began, .began),
            (.stationary, .stationary),
            (.changed, .changed),
            (.ended, .ended),
            (.cancelled, .cancelled),
            (.mayBegin, .mayBegin),
        ]
        self = Self(flags.compactMap { appKit, wheel in phase.contains(appKit) ? wheel : nil })
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let momentumHandoffDelay: TimeInterval = 0.1

// --- [MODELS] --------------------------------------------------------------------------

public struct WheelSample: Equatable, Sendable {
    public let delta: CGFloat
    public let isPrecise: Bool
    public let isOnAxis: Bool
    public let phase: WheelPhase
    public let isMomentum: Bool
    public let timestamp: TimeInterval

    public init(
        delta: CGFloat,
        isPrecise: Bool,
        isOnAxis: Bool = true,
        phase: WheelPhase = [],
        isMomentum: Bool = false,
        timestamp: TimeInterval = 0,
    ) {
        self.delta = delta
        self.isPrecise = isPrecise
        self.isOnAxis = isOnAxis
        self.phase = phase
        self.isMomentum = isMomentum
        self.timestamp = timestamp
    }

    public init?(_ event: NSEvent, axis: Axis) {
        guard event.type == .scrollWheel else { return nil }
        let (along, across) =
            axis == .horizontal
            ? (event.scrollingDeltaX, event.scrollingDeltaY)
            : (event.scrollingDeltaY, event.scrollingDeltaX)
        let momentum = WheelPhase(appKitPhase: event.momentumPhase)
        let phase = momentum.isEmpty ? WheelPhase(appKitPhase: event.phase) : momentum
        guard along.isFinite, across.isFinite, phase.isDisjoint(with: .mayBegin) else { return nil }
        self.init(
            delta: along,
            isPrecise: event.hasPreciseScrollingDeltas,
            isOnAxis: abs(along) >= abs(across),
            phase: phase,
            isMomentum: !momentum.isEmpty,
            timestamp: event.timestamp,
        )
    }

    public var startsSequence: Bool {
        phase.isEmpty || (!isMomentum && begins)
    }

    var begins: Bool {
        phase.contains(.began) && phase.isDisjoint(with: [.ended, .cancelled])
    }
}

public enum WheelSequence<Position: Equatable> {
    case idle
    case direct(position: Position?, timestamp: TimeInterval)
    case handoff(position: Position?, timestamp: TimeInterval)
    case momentum(position: Position?)

    // --- [HANDOFF]

    public static var handoffDelay: Duration { .seconds(momentumHandoffDelay) }

    public var pendingSnap: Self? {
        if case .handoff = self { return self }
        return nil
    }

    public var unsettledPosition: Position? {
        switch self {
            case .direct(let position, _), .handoff(let position, _), .momentum(let position): position
            case .idle: nil
        }
    }

    public var withoutPosition: Self {
        switch self {
            case .idle: .idle
            case .direct(_, let timestamp): .direct(position: nil, timestamp: timestamp)
            case .handoff(_, let timestamp): .handoff(position: nil, timestamp: timestamp)
            case .momentum: .momentum(position: nil)
        }
    }

    // --- [TRANSITIONS]

    public func rejectingWrite(for sample: WheelSample, committed: Bool) -> Self {
        sample.startsSequence && !committed ? .idle : withoutPosition
    }

    public func receiving(
        _ sample: WheelSample,
        position: Position,
        advance: (Position) -> Position?,
        settle: (Position) -> Position,
    ) -> (sequence: Self, position: Position, consumed: Bool)? {
        let phase = sample.phase
        guard phase.isDisjoint(with: .mayBegin) else { return nil }
        let canStart = sample.isOnAxis && sample.delta != 0
        if phase.isEmpty {
            guard canStart, let next = advance(position) else { return nil }
            let settled = settle(next)
            guard settled != position else { return nil }
            return (.idle, settled, true)
        }
        let cancelled = phase.contains(.cancelled)
        let ended = phase.contains(.ended)
        if sample.startsSequence {
            guard canStart, let next = advance(position) else {
                return (.idle, unsettledPosition == position ? settle(position) : position, false)
            }
            return (.direct(position: next, timestamp: sample.timestamp), next, true)
        }

        let expected: Position?
        switch (sample.isMomentum, self) {
            case (false, .direct(let previousPosition, _)):
                expected = previousPosition
            case (true, .momentum) where sample.begins:
                return (.idle, unsettledPosition == position ? settle(position) : position, false)
            case (true, .momentum(let previousPosition)):
                expected = previousPosition
            case (true, .handoff(let previousPosition, let timestamp)),
                (true, .direct(let previousPosition, let timestamp)):
                let elapsed = sample.timestamp - timestamp
                guard sample.begins || cancelled, elapsed >= 0, elapsed <= momentumHandoffDelay else { return nil }
                expected = previousPosition
            default:
                return nil
        }
        let ownsPosition = expected == position
        if cancelled { return (.idle, ownsPosition ? settle(position) : position, true) }
        let next = ownsPosition && sample.delta != 0 ? advance(position) ?? position : position
        let continued = ownsPosition ? next : nil
        return switch (sample.isMomentum, ended) {
            case (false, false): (.direct(position: continued, timestamp: sample.timestamp), next, true)
            case (false, true): (.handoff(position: continued, timestamp: sample.timestamp), next, true)
            case (true, false): (.momentum(position: continued), next, true)
            case (true, true): (.idle, ownsPosition ? settle(next) : position, true)
        }
    }
}

extension WheelSequence: Equatable {}
extension WheelSequence: Sendable where Position: Sendable {}

public struct UnboundedScrollPosition: Equatable, Sendable {
    public private(set) var page: Int
    public private(set) var fraction: CGFloat = 0

    public init(page: Int = 0) {
        self.page = page
    }

    public mutating func advance(by pages: CGFloat) {
        guard pages.isFinite, pages != 0 else { return }
        let displaced = fraction + pages
        let lower = displaced.rounded(.down)
        let remainder = displaced - lower
        let nearest = lower + (remainder > 0.5 || (remainder == 0.5 && pages > 0) ? 1 : 0)
        guard let increment = Int(exactly: nearest) else { return }
        let (next, overflow) = page.addingReportingOverflow(increment)
        guard !overflow else { return }
        page = next
        fraction = displaced - CGFloat(increment)
    }

    public mutating func snap() {
        fraction = 0
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class WheelReceiver: NSView {
    public var onScroll: (@MainActor (NSEvent) -> Bool)?

    public override func scrollWheel(with event: NSEvent) {
        if onScroll?(event) != true {
            super.scrollWheel(with: event)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onWheelScroll(_ onScroll: @escaping @MainActor (NSEvent) -> Bool) -> some View {
        background {
            WheelInput(onScroll: onScroll)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WheelInput: NSViewRepresentable {
    public let onScroll: @MainActor (NSEvent) -> Bool

    public init(onScroll: @escaping @MainActor (NSEvent) -> Bool) {
        self.onScroll = onScroll
    }

    public func makeNSView(context _: Context) -> WheelReceiver {
        WheelReceiver()
    }

    public func updateNSView(_ view: WheelReceiver, context _: Context) {
        view.onScroll = onScroll
    }

    public static func dismantleNSView(_ view: WheelReceiver, coordinator _: Void) {
        view.onScroll = nil
    }
}

public struct UnboundedScrollInput: View {
    // --- [CONFIGURATION]

    private enum PointerDragState {
        case rejected
        case tracking(distance: CGFloat, expected: UnboundedScrollPosition)
        case awaitingSettlement(UnboundedScrollPosition)
    }

    private let axis: Axis
    private let pageLength: CGFloat
    private let snapping: Bool
    private let allowsPointerDrag: Bool
    private let label: Text
    @Binding private var position: UnboundedScrollPosition
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @State private var pointerDrag: PointerDragState?
    @State private var wheelSequence = WheelSequence<UnboundedScrollPosition>.idle

    public init?(
        _ position: Binding<UnboundedScrollPosition>,
        pageLength: CGFloat,
        label: Text,
        axis: Axis = .horizontal,
        snapping: Bool = true,
        allowsPointerDrag: Bool = true,
    ) {
        guard pageLength.isFinite, pageLength > 0 else { return nil }
        _position = position
        self.axis = axis
        self.pageLength = pageLength
        self.label = label
        self.snapping = snapping
        self.allowsPointerDrag = allowsPointerDrag
    }

    private var sign: CGFloat {
        axis == .horizontal && direction == .rightToLeft ? -1 : 1
    }

    private var acceptsPointerDrag: Bool {
        allowsPointerDrag && isEnabled
    }

    private var isTrackingPointer: Bool {
        switch pointerDrag {
            case .tracking, .awaitingSettlement: true
            case .rejected, nil: false
        }
    }

    // --- [PRESENTATION]

    public var body: some View {
        let back: KeyEquivalent = axis == .horizontal ? .leftArrow : .upArrow
        let forward: KeyEquivalent = axis == .horizontal ? .rightArrow : .downArrow
        let handoffTimestamp: TimeInterval? = if case .handoff(_, let timestamp) = wheelSequence { timestamp } else { nil }
        let dragAxis: Drag.AxisLock = axis == .horizontal ? .horizontal : .vertical

        WheelInput(onScroll: receiveScroll)
            .pointerDrag(
                Drag.Configuration(minimumDistance: 0, axisLock: dragAxis, isCancellableByScrollGesture: true, cancelsOnEscape: true),
                isEnabled: acceptsPointerDrag,
                onTransition: handleDragTransition,
            )
            .task(id: handoffTimestamp) {
                guard let handoffTimestamp else { return }
                do {
                    try await Task.sleep(for: WheelSequence<UnboundedScrollPosition>.handoffDelay)
                } catch {
                    return
                }
                guard !Task.isCancelled, case .handoff(let releasedPosition, let timestamp) = wheelSequence, timestamp == handoffTimestamp else {
                    return
                }
                wheelSequence = .idle
                if let releasedPosition { settleIfCurrent(releasedPosition) }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { finishInput() }
            }
            .onChange(of: acceptsPointerDrag) { _, enabled in
                if !enabled { finishPointerDrag() }
            }
            .onDisappear(perform: finishInput)
            .allowsHitTesting(isEnabled)
            .focusable(isEnabled, interactions: .activate)
            .onKeyPress(keys: [back, forward]) { press in
                guard isEnabled, !isTrackingPointer, press.modifiers.isDisjoint(with: [.control, .command, .option, .shift]) else {
                    return .ignored
                }
                return step((press.key == back ? -1 : 1) * sign) ? .handled : .ignored
            }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(Text(position.page, format: .number))
            .accessibilityAdjustableAction { adjustment in
                guard isEnabled, !isTrackingPointer else { return }
                switch adjustment {
                    case .increment: _ = step(1)
                    case .decrement: _ = step(-1)
                    @unknown default: break
                }
            }
    }

    // --- [POINTER_DRAG]

    private func handleDragTransition(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?):
                applyDrag(translation: sample.translation, ended: false)
            case (.ended, let sample?):
                applyDrag(translation: sample.translation, ended: true)
            case (.cancelled, _):
                finishPointerDrag()
            default:
                break
        }
    }

    private func applyDrag(translation: CGSize, ended: Bool) {
        guard acceptsPointerDrag else { return }
        let (distance, across) = axis == .horizontal ? (translation.width, translation.height) : (translation.height, translation.width)
        let current = position
        let hadPosition = isTrackingPointer
        let previousDistance: CGFloat
        switch pointerDrag {
            case nil where abs(distance) >= abs(across):
                previousDistance = 0
            case .tracking(let previous, let expected) where expected == current:
                previousDistance = previous
            case .awaitingSettlement(let expected) where expected == current:
                if ended { finishPointerDrag() }
                return
            default:
                pointerDrag = ended ? nil : .rejected
                return
        }

        var next = current
        next.advance(by: sign * (previousDistance - distance) / pageLength)
        if ended { pointerDrag = nil }
        guard next != current || hadPosition else { return }
        let proposed = ended ? settled(next) : next
        if proposed != current { position = proposed }
        let applied = position
        guard applied == proposed else {
            let ownsPosition = hadPosition && applied == current
            switch (ended, ownsPosition) {
                case (false, true):
                    pointerDrag = .awaitingSettlement(current)
                case (false, false):
                    pointerDrag = .rejected
                case (true, true) where settled(current) != proposed:
                    commit(settled(current))
                case (true, true), (true, false):
                    break
            }
            return
        }
        if proposed != current { wheelSequence = wheelSequence.withoutPosition }
        if !ended { pointerDrag = .tracking(distance: distance, expected: proposed) }
    }

    private func finishPointerDrag() {
        switch pointerDrag.take() {
            case .tracking(_, let expected), .awaitingSettlement(let expected): settleIfCurrent(expected)
            case .rejected, nil: break
        }
    }

    // --- [SCROLL_WHEEL]

    private func finishInput() {
        finishPointerDrag()
        let unsettled = wheelSequence.unsettledPosition
        wheelSequence = .idle
        if let unsettled { settleIfCurrent(unsettled) }
    }

    private func receiveScroll(_ event: NSEvent) -> Bool {
        guard isEnabled, let sample = WheelSample(event, axis: axis) else { return false }
        let pages = sign * (sample.isPrecise ? -sample.delta / pageLength : -sample.delta)
        let current = position
        guard
            let next = wheelSequence.receiving(
                sample,
                position: current,
                advance: { currentPos in
                    guard !isTrackingPointer else { return nil }
                    var updated = currentPos
                    updated.advance(by: pages)
                    return updated != currentPos ? updated : nil
                },
                settle: settled,
            )
        else { return false }
        if next.position != current {
            let committed = commit(next.position)
            if position != next.position {
                wheelSequence = next.sequence.rejectingWrite(for: sample, committed: committed)
                return next.consumed && (!sample.startsSequence || committed)
            }
        }
        if wheelSequence != next.sequence { wheelSequence = next.sequence }
        return next.consumed
    }

    // --- [POSITION]

    private func settled(_ current: UnboundedScrollPosition) -> UnboundedScrollPosition {
        var next = current
        if snapping { next.snap() }
        return next
    }

    private func settleIfCurrent(_ expected: UnboundedScrollPosition) {
        if position == expected { commit(settled(expected)) }
    }

    @discardableResult
    private func commit(_ next: UnboundedScrollPosition) -> Bool {
        let current = position
        guard next != current else { return false }
        position = next
        return position != current
    }

    private func step(_ pages: CGFloat) -> Bool {
        var next = position
        next.snap()
        next.advance(by: pages)
        guard commit(next) else { return false }
        wheelSequence = wheelSequence.withoutPosition
        return true
    }
}
