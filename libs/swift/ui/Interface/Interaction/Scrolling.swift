internal import AppKit
public import CoreGraphics
internal import Foundation
public import SwiftUI

// --- [CONSTANTS] -------------------------------------------------------------------------

private let momentumHandoff: TimeInterval = 0.1

// --- [MODELS] ----------------------------------------------------------------------------

public struct UnboundedScrollPosition: Equatable, Sendable {
    public private(set) var page: Int
    public private(set) var fraction: CGFloat = 0

    public init(page: Int = 0) {
        self.page = page
    }

    public mutating func advance(by pages: CGFloat) {
        guard pages != 0 else { return }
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

struct WheelSample {
    let delta: CGFloat
    let isPrecise: Bool
    fileprivate let isOnAxis: Bool
    fileprivate let phase: NSEvent.Phase
    fileprivate let isMomentum: Bool
    fileprivate let timestamp: TimeInterval

    init?(_ event: NSEvent, axis: Axis) {
        guard event.type == .scrollWheel else { return nil }
        let (along, across) =
            axis == .horizontal
            ? (event.scrollingDeltaX, event.scrollingDeltaY)
            : (event.scrollingDeltaY, event.scrollingDeltaX)
        let momentum = event.momentumPhase
        let phase = momentum.isEmpty ? event.phase : momentum
        guard along.isFinite, across.isFinite, phase.isDisjoint(with: .mayBegin) else { return nil }
        delta = along
        isPrecise = event.hasPreciseScrollingDeltas
        isOnAxis = abs(along) >= abs(across)
        self.phase = phase
        isMomentum = !momentum.isEmpty
        timestamp = event.timestamp
    }

    var startsSequence: Bool { phase.isEmpty || (!isMomentum && begins) }

    fileprivate var begins: Bool { phase.contains(.began) && phase.isDisjoint(with: [.ended, .cancelled]) }
}

enum WheelSequence<Position: Equatable>: Equatable {
    case idle
    case direct(position: Position?, timestamp: TimeInterval)
    case handoff(position: Position?, timestamp: TimeInterval)
    case momentum(position: Position?)

    // --- [HANDOFF]

    static var handoffDelay: Duration { .seconds(momentumHandoff) }

    var pendingSnap: Self? {
        if case .handoff = self { return self }
        return nil
    }

    var unsettledPosition: Position? {
        switch self {
            case .direct(let position, _), .handoff(let position, _), .momentum(let position): position
            case .idle: nil
        }
    }

    // --- [TRANSITIONS]

    func rejectingWrite(for sample: WheelSample, committed: Bool) -> Self {
        sample.startsSequence && !committed ? .idle : withoutPosition
    }

    fileprivate var withoutPosition: Self {
        switch self {
            case .idle: .idle
            case .direct(_, let timestamp): .direct(position: nil, timestamp: timestamp)
            case .handoff(_, let timestamp): .handoff(position: nil, timestamp: timestamp)
            case .momentum: .momentum(position: nil)
        }
    }

    func receiving(
        _ sample: WheelSample,
        position: Position,
        advance: (Position) -> Position?,
        settle: (Position) -> Position,
    ) -> (sequence: Self, position: Position, consumed: Bool)? {
        let phase = sample.phase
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
                guard sample.begins || cancelled, elapsed >= 0, elapsed <= momentumHandoff else { return nil }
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

// --- [SERVICES] --------------------------------------------------------------------------

class WheelReceiver: NSView {
    var onScroll: (@MainActor (NSEvent) -> Bool)?

    override final func scrollWheel(with event: NSEvent) {
        if onScroll?(event) != true { super.scrollWheel(with: event) }
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

extension ScrollGeometry {
    func isNear(_ edge: Edge, within screens: CGFloat, layoutDirection: LayoutDirection) -> Bool {
        let visible = visibleRect
        let (remaining, axisLength): (CGFloat, CGFloat) =
            switch (edge, layoutDirection) {
                case (.top, _): (visible.minY, visible.height)
                case (.bottom, _): (contentSize.height - visible.maxY, visible.height)
                case (.leading, .leftToRight), (.trailing, .rightToLeft): (visible.minX, visible.width)
                case (.trailing, .leftToRight), (.leading, .rightToLeft): (contentSize.width - visible.maxX, visible.width)
                @unknown default: (.infinity, 0)
            }
        return axisLength > 0 && axisLength.isFinite && remaining.isFinite && screens.isFinite
            && remaining / axisLength <= max(0, screens)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct UnboundedScrollInput: View {
    // --- [CONFIGURATION]

    private let axis: Axis
    private let pageLength: CGFloat
    private let snapping: Bool
    private let allowsPointerDrag: Bool
    private let label: Text
    @Binding private var position: UnboundedScrollPosition
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction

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

    // --- [DELIVERY]

    public var body: some View {
        let back: KeyEquivalent = axis == .horizontal ? .leftArrow : .upArrow
        let forward: KeyEquivalent = axis == .horizontal ? .rightArrow : .downArrow
        let handoffTimestamp: TimeInterval? = if case .handoff(_, let timestamp) = wheelSequence { timestamp } else { nil }
        WheelInput(onScroll: receiveScroll)
            .gesture(
                DragGesture(inputKinds: .pointer)
                    .updating($isDragging) { _, active, _ in active = true }
                    .onChanged { drag($0, ended: false) }
                    .onEnded { drag($0, ended: true) },
                isEnabled: acceptsPointerDrag,
            )
            .onChange(of: isDragging) { _, active in
                if !active { finishPointerDrag() }
            }
            .task(id: handoffTimestamp) {
                guard let handoffTimestamp else { return }
                do {
                    try await Task.sleep(for: type(of: wheelSequence).handoffDelay)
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

    private var sign: CGFloat { axis == .horizontal && direction == .rightToLeft ? -1 : 1 }

    // --- [POINTER_DRAG]

    private enum PointerDrag {
        case rejected
        case tracking(distance: CGFloat, expected: UnboundedScrollPosition)
        case awaitingSettlement(UnboundedScrollPosition)
    }

    @GestureState private var isDragging = false
    @State private var pointerDrag: PointerDrag?
    private var acceptsPointerDrag: Bool { allowsPointerDrag && isEnabled }
    private var isTrackingPointer: Bool {
        switch pointerDrag {
            case .tracking, .awaitingSettlement: true
            case .rejected, nil: false
        }
    }

    private func drag(_ value: DragGesture.Value, ended: Bool) {
        guard acceptsPointerDrag else { return }
        let translation = value.translation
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
            if !ended {
                pointerDrag = ownsPosition ? .awaitingSettlement(current) : .rejected
            } else if ownsPosition {
                let resting = settled(current)
                if resting != proposed { commit(resting) }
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

    @State private var wheelSequence = WheelSequence<UnboundedScrollPosition>.idle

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
                advance: { position in
                    guard !isTrackingPointer else { return nil }
                    var next = position
                    next.advance(by: pages)
                    return next != position ? next : nil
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

private struct WheelInput: NSViewRepresentable {
    let onScroll: @MainActor (NSEvent) -> Bool

    func makeNSView(context _: Context) -> WheelReceiver {
        WheelReceiver()
    }

    func updateNSView(_ view: WheelReceiver, context _: Context) {
        view.onScroll = onScroll
    }

    static func dismantleNSView(_ view: WheelReceiver, coordinator _: Void) {
        view.onScroll = nil
    }
}
