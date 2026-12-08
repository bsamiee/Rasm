package import CoreGraphics
package import Foundation
package import Host
package import OrderedCollections

// --- [CONSTANTS] -----------------------------------------------------------------------

private let maxWindowHistoryEntries = 128

// --- [MODELS] --------------------------------------------------------------------------

package struct WindowHistory: Sendable {
    // --- [CHANGES]

    package enum Change: Sendable {
        case place(WindowArrangement)
        case undo(in: CGRect? = nil)
        case cycle(Cycle, Selection)
        case stash(WindowArrangement, on: Display, edge: CGRectEdge, visible: CGFloat)
        case peek
        case reveal
        case restore(in: CGRect? = nil)
    }

    package struct Cycle: Sendable {
        let id: UUID
        let occurrences: OrderedDictionary<UUID, WindowArrangement>

        package init(id: UUID, occurrences: OrderedDictionary<UUID, WindowArrangement>) {
            self.id = id
            self.occurrences = occurrences
        }
    }

    package enum Selection: Sendable {
        case restart
        case resume
        case advance
        case reverse
    }

    // --- [STASH]

    package struct Stash: Sendable {
        // --- [STATE]

        package enum Exposure: Equatable, Sendable {
            case peeked, revealed
        }

        package let display: Display
        package let edge: CGRectEdge
        package fileprivate(set) var peekFrame: CGRect
        package fileprivate(set) var revealedFrame: CGRect
        package fileprivate(set) var exposure: Exposure

        package var exposedFrame: CGRect { peekFrame.intersection(display.bounds) }

        fileprivate var frame: CGRect {
            switch exposure {
                case .peeked: peekFrame
                case .revealed: revealedFrame
            }
        }

        // --- [PLACEMENT]

        fileprivate init?(arrangement: WindowArrangement, on display: Display, edge: CGRectEdge, visible: CGFloat, exposure: Exposure) {
            let bounds = display.bounds
            let frame = arrangement.frame
            guard Self.exposure(of: frame, on: bounds, along: edge) == .revealed,
                bounds.contains(arrangement.usableBounds), visible.isFinite, visible > 0
            else { return nil }
            let projection: (origin: CGPoint, depth: CGFloat) =
                switch edge {
                    case .minXEdge: (CGPoint(x: bounds.minX + visible - frame.width, y: frame.minY), min(frame.width, bounds.width))
                    case .maxXEdge: (CGPoint(x: bounds.maxX - visible, y: frame.minY), min(frame.width, bounds.width))
                    case .minYEdge: (CGPoint(x: frame.minX, y: bounds.minY + visible - frame.height), min(frame.height, bounds.height))
                    case .maxYEdge: (CGPoint(x: frame.minX, y: bounds.maxY - visible), min(frame.height, bounds.height))
                }
            let peek = CGRect(origin: projection.origin, size: frame.size)
            guard visible < projection.depth, Self.exposure(of: peek, on: bounds, along: edge) == .peeked else { return nil }
            self.display = display
            self.edge = edge
            peekFrame = peek
            revealedFrame = frame
            self.exposure = exposure
        }

        package func conflicts(with other: Self, minimumExposedSpan: CGFloat) -> Bool {
            guard display.id == other.display.id, edge == other.edge else { return false }
            let first = exposedFrame
            let second = other.exposedFrame
            let shared = first.intersection(second)
            guard !shared.isEmpty else { return false }
            let unshared: CGFloat =
                switch edge {
                    case .minXEdge, .maxXEdge: min(first.height, second.height) - shared.height
                    case .minYEdge, .maxYEdge: min(first.width, second.width) - shared.width
                }
            return unshared <= 0 || unshared < minimumExposedSpan
        }

        fileprivate func accepting(_ observed: CGRect) -> Self? {
            guard Self.exposure(of: observed, on: display.bounds, along: edge) == exposure else { return nil }
            var accepted = self
            switch exposure {
                case .peeked: accepted.peekFrame = observed
                case .revealed: accepted.revealedFrame = observed
            }
            return accepted
        }

        private static func exposure(of frame: CGRect, on bounds: CGRect, along edge: CGRectEdge) -> Exposure? {
            guard WindowHistory.isFrame(frame), WindowHistory.isFrame(bounds) else { return nil }
            let exposed = frame.intersection(bounds)
            guard DesktopGeometry.isUsable(exposed) else { return nil }
            let (offscreen, hasUncoveredDepth): (Bool, Bool) =
                switch edge {
                    case .minXEdge: (frame.minX < bounds.minX, exposed.width < bounds.width)
                    case .maxXEdge: (frame.maxX > bounds.maxX, exposed.width < bounds.width)
                    case .minYEdge: (frame.minY < bounds.minY, exposed.height < bounds.height)
                    case .maxYEdge: (frame.maxY > bounds.maxY, exposed.height < bounds.height)
                }
            return switch (offscreen, hasUncoveredDepth) {
                case (false, _): .revealed
                case (true, true): .peeked
                case (true, false): nil
            }
        }
    }

    // --- [RECORDS]

    fileprivate enum Transition: Sendable {
        case place
        case cycle(parent: UUID, occurrence: UUID)
        case undo(at: Int)
        case stash(Stash)
    }

    struct Placement: Sendable {
        let frame: CGRect
        fileprivate let transition: Transition
        let arrangement: WindowArrangement?
    }

    private struct Record: Sendable {
        let initial: CGRect
        private var placements: [CGRect]
        var stash: Stash?
        var cursors: OrderedDictionary<UUID, UUID> = [:]

        init(frame: CGRect) {
            initial = frame
            placements = [frame]
        }

        func undo(from before: CGRect, in bounds: CGRect?) -> (index: Int, frame: CGRect)? {
            let candidates = placements.indices.dropLast(stash == nil ? 1 : 0).reversed()
            return candidates.lazy.compactMap { (index: Int) -> (index: Int, frame: CGRect)? in
                guard let frame = WindowHistory.fitting(placements[index], in: bounds), stash != nil || frame != before else { return nil }
                return (index, frame)
            }.first
        }

        mutating func apply(_ transition: Transition, from before: CGRect, to after: CGRect) {
            switch transition {
                case .place, .cycle:
                    if before != after || stash != nil {
                        if stash == nil { append(before) }
                        append(after)
                    }
                    if case .cycle(let parent, let occurrence) = transition {
                        cursors.removeValue(forKey: parent)
                        cursors[parent] = occurrence
                        if cursors.count > maxWindowHistoryEntries { cursors.removeFirst() }
                    }
                    stash = nil
                case .undo(let index):
                    placements.removeSubrange(index...)
                    append(after)
                    stash = nil
                case .stash(let next):
                    if stash == nil { append(before) }
                    stash = next
            }
        }

        private mutating func append(_ frame: CGRect) {
            guard placements.last != frame else { return }
            if placements.count == maxWindowHistoryEntries { placements.removeFirst() }
            placements.append(frame)
        }
    }

    private final class Motion: Sendable {
        let id = UUID()
        let initial: CGRect
        private let ticks: AsyncStream<CGFloat>.Continuation

        init(from initial: CGRect, ticks: AsyncStream<CGFloat>.Continuation) {
            self.initial = initial
            self.ticks = ticks
        }

        deinit { ticks.finish() }
    }

    private var records: [CGWindowID: Record] = [:]
    private var motions: [CGWindowID: Motion] = [:]

    package init() {}

    package func initialFrame(for window: CGWindowID) -> CGRect? { records[window]?.initial }

    package func stash(for window: CGWindowID) -> Stash? { records[window]?.stash }

    package mutating func remove(_ window: CGWindowID) {
        stopMotion(of: window)
        records[window] = nil
    }

    mutating func record(window: CGWindowID, before: CGRect, after: CGRect) {
        guard window != kCGNullWindowID, before != after, Self.isFrame(before), Self.isFrame(after) else { return }
        records[window, default: Record(frame: before)].apply(.place, from: before, to: after)
    }

    // --- [TRANSACTIONS]

    package func frame(for change: Change, of window: CGWindowID, from before: CGRect) -> CGRect? {
        target(for: change, of: window, from: before)?.frame
    }

    mutating func record(_ pending: Placement, for window: CGWindowID, from before: CGRect, to after: CGRect) throws(ApplicationFailure) {
        let transition: Transition? =
            switch pending.transition {
                case .stash(let stash): stash.accepting(after).map(Transition.stash)
                case .undo where pending.frame != before && after == before: nil
                case .place, .cycle, .undo: pending.transition
            }
        guard let transition, Self.isFrame(after) else {
            throw ApplicationFailure(subject: "window \(window)", reason: .readBack(.rect(after)))
        }
        records[window, default: Record(frame: before)].apply(transition, from: before, to: after)
    }

    func target(for change: Change, of window: CGWindowID, from before: CGRect) -> Placement? {
        guard window != kCGNullWindowID, Self.isFrame(before) else { return nil }
        let record = records[window]
        switch change {
            case .place(let arrangement): return Placement(frame: arrangement.frame, transition: .place, arrangement: arrangement)
            case .undo(let bounds):
                guard let undo = record?.undo(from: before, in: bounds) else { return nil }
                return Placement(frame: undo.frame, transition: .undo(at: undo.index), arrangement: nil)
            case .cycle(let cycle, let selection):
                let occurrences = cycle.occurrences
                let count = occurrences.count
                guard count > 0 else { return nil }
                let occurrence = record?.cursors[cycle.id]
                let cursor = occurrence.flatMap(occurrences.index(forKey:))
                let index: Int =
                    switch (selection, cursor) {
                        case (.advance, let index?): index == count - 1 ? 0 : index + 1
                        case (.reverse, let index?): index == 0 ? count - 1 : index - 1
                        case (.resume, let index?): index
                        case (.restart, _), (_, nil): 0
                    }
                let choice = occurrences.elements[index]
                return Placement(frame: choice.value.frame, transition: .cycle(parent: cycle.id, occurrence: choice.key), arrangement: choice.value)
            case .stash(let arrangement, let display, let edge, let visible):
                guard let stash = Stash(arrangement: arrangement, on: display, edge: edge, visible: visible, exposure: record?.stash?.exposure ?? .peeked) else { return nil }
                return Placement(frame: stash.frame, transition: .stash(stash), arrangement: nil)
            case .peek, .reveal:
                guard var stash = record?.stash else { return nil }
                if case .peek = change { stash.exposure = .peeked } else { stash.exposure = .revealed }
                return Placement(frame: stash.frame, transition: .stash(stash), arrangement: nil)
            case .restore(let bounds):
                guard let record, record.stash != nil, let frame = Self.fitting(record.initial, in: bounds) else { return nil }
                return Placement(frame: frame, transition: .place, arrangement: nil)
        }
    }

    // --- [MOTION]

    mutating func startMotion(of window: CGWindowID, from initial: CGRect, ticks: AsyncStream<CGFloat>.Continuation) -> UUID {
        let motion = Motion(from: initial, ticks: ticks)
        motions[window] = motion
        return motion.id
    }

    func isMoving(_ window: CGWindowID, as id: UUID) -> Bool { motions[window]?.id == id }

    @discardableResult
    mutating func stopMotion(of window: CGWindowID, matching id: UUID? = nil) -> CGRect? {
        guard let motion = motions[window], id == nil || motion.id == id else { return nil }
        motions[window] = nil
        return motion.initial
    }

    // --- [GEOMETRY]

    private static func fitting(_ frame: CGRect, in bounds: CGRect?) -> CGRect? {
        guard let bounds else { return frame }
        return WindowArrangement.resolve(.sized(.points(frame.size), at: .global(frame.origin), alignment: .zero), in: bounds)?.frame
    }

    private static func isFrame(_ frame: CGRect) -> Bool {
        frame.size.width > 0 && frame.size.height > 0 && DesktopGeometry.isUsable(frame)
    }
}
