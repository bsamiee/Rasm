package import Errors
public import CoreGraphics
internal import Synchronization
internal import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum WriteLane: Int, Hashable, Sendable, CaseIterable {
    case ordinary = 0
    case park = 1
    case closing = 2
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FrameWriteRequest: Equatable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let pid: pid_t
    public let targetFrame: CGRect
    public let lane: WriteLane
    public let mode: FrameWriteMode?

    // --- [INITIALIZATION]

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        targetFrame: CGRect,
        lane: WriteLane = .ordinary,
        mode: FrameWriteMode? = nil,
    ) {
        self.windowID = windowID
        self.pid = pid
        self.targetFrame = targetFrame
        self.lane = lane
        self.mode = mode
    }
}

package struct FrameBatchReport: Equatable, Sendable {
    // --- [OUTCOMES]

    fileprivate enum Outcome: Equatable, Sendable {
        case applied(CGRect)
        case skippedStale
        case failure(DomainError<WindowServerReason>)
    }

    private let outcomes: [CGWindowID: Outcome]

    fileprivate init(_ outcomes: [CGWindowID: Outcome] = [:]) {
        self.outcomes = outcomes
    }

    // --- [PROJECTIONS]

    package var applied: [CGWindowID: CGRect] {
        outcomes.compactMapValues { outcome in
            guard case .applied(let frame) = outcome else { return nil }
            return frame
        }
    }

    package var skippedStale: Set<CGWindowID> {
        Set(outcomes.compactMap { id, outcome in outcome == .skippedStale ? id : nil })
    }

    package var failures: [CGWindowID: DomainError<WindowServerReason>] {
        outcomes.compactMapValues { outcome in
            guard case .failure(let error) = outcome else { return nil }
            return error
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class LockedWindowGenerationMap: Sendable {
    // --- [STATE]

    private struct State: Sendable {
        var next: UInt64 = 0
        var generations: [CGWindowID: UInt64] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    // --- [GENERATIONS]

    @discardableResult
    public func advance(windowID: CGWindowID) -> UInt64 {
        state.withLock { current in
            current.next &+= 1
            current.generations[windowID] = current.next
            return current.next
        }
    }

    public func current(windowID: CGWindowID) -> UInt64 {
        state.withLock { current in current.generations[windowID, default: 0] }
    }

    public func isCurrent(windowID: CGWindowID, generation: UInt64) -> Bool {
        current(windowID: windowID) == generation
    }

    public func remove(windowID: CGWindowID) {
        _ = state.withLock { current in current.generations.removeValue(forKey: windowID) }
    }
}

package final class FrameBatchWriter: Sendable {
    // --- [MAILBOX]

    private struct QueuedWrite: Sendable {
        let request: FrameWriteRequest
        let generation: UInt64
    }

    // --- [PROPERTIES]

    private let mailbox = Mutex<[CGWindowID: QueuedWrite]>([:])
    package let generations: LockedWindowGenerationMap
    private let accessor: AXWindowAccess
    private let ownWindows: OwnWindowRegistry?
    private let policy: FrameWritePolicy
    private let isAssistiveTechnologyActive: @Sendable () async -> Bool

    // --- [INITIALIZATION]

    package init(
        accessor: AXWindowAccess,
        ownWindows: OwnWindowRegistry? = nil,
        policy: FrameWritePolicy = .default,
        generations: LockedWindowGenerationMap = LockedWindowGenerationMap(),
        isAssistiveTechnologyActive: @escaping @Sendable () async -> Bool = FrameWriter.systemAssistiveTechnologyActive,
    ) {
        self.accessor = accessor
        self.ownWindows = ownWindows
        self.policy = policy
        self.generations = generations
        self.isAssistiveTechnologyActive = isAssistiveTechnologyActive
    }

    // --- [ENQUEUE]

    package func enqueue(_ request: FrameWriteRequest) {
        mailbox.withLock { state in
            let generation = generations.advance(windowID: request.windowID)
            state[request.windowID] = QueuedWrite(request: request, generation: generation)
        }
    }

    package func enqueue(_ requests: Span<FrameWriteRequest>) {
        mailbox.withLock { state in
            for index in requests.indices {
                let request = requests[index]
                let generation = generations.advance(windowID: request.windowID)
                state[request.windowID] = QueuedWrite(request: request, generation: generation)
            }
        }
    }

    package func enqueue(_ requests: [FrameWriteRequest]) {
        enqueue(requests.span)
    }

    package var pendingCount: Int {
        mailbox.withLock(\.count)
    }

    // --- [FLUSH]

    package func flush() async -> FrameBatchReport {
        let drained = drainMailbox()
        guard !drained.isEmpty else { return FrameBatchReport() }

        enum DispatchedEntry: Sendable {
            case handled(CGWindowID, FrameBatchReport.Outcome)
            case external(QueuedWrite)
        }

        let dispatched: [DispatchedEntry] =
            if let ownWindows {
                await MainActor.run {
                    drained.map { entry in
                        let windowID = entry.request.windowID
                        guard generations.isCurrent(windowID: windowID, generation: entry.generation) else {
                            return .handled(windowID, .skippedStale)
                        }
                        do throws(DomainError<WindowServerReason>) {
                            let actual = try FrameWriter.applyOwnWindow(entry.request.targetFrame, to: windowID, registry: ownWindows, policy: policy)
                            return actual.map { .handled(windowID, .applied($0)) } ?? .external(entry)
                        } catch {
                            return .handled(windowID, .failure(error))
                        }
                    }
                }
            } else {
                drained.map { entry in .external(entry) }
            }

        let ownOutcomes = Dictionary(
            uniqueKeysWithValues: dispatched.compactMap { item -> (CGWindowID, FrameBatchReport.Outcome)? in
                guard case .handled(let windowID, let outcome) = item else { return nil }
                return (windowID, outcome)
            }
        )
        let externalEntries = dispatched.compactMap { item -> QueuedWrite? in
            guard case .external(let entry) = item else { return nil }
            return entry
        }
        guard !externalEntries.isEmpty else { return FrameBatchReport(ownOutcomes) }
        let workAreas =
            externalEntries.contains { entry in (entry.request.mode ?? policy.mode) == .automatic }
            ? await FrameWriter.resolveWorkAreas(nil, mode: .automatic) : []
        return await withTaskGroup(of: [CGWindowID: FrameBatchReport.Outcome].self) { group in
            for (pid, entries) in Dictionary(grouping: externalEntries, by: \.request.pid) {
                group.addTask { await self.applyBatchForPID(pid, entries: entries, workAreas: workAreas) }
            }
            let outcomes = await group.reduce(into: ownOutcomes) { current, incoming in current.merge(incoming) { _, latest in latest } }
            return FrameBatchReport(outcomes)
        }
    }

    // --- [MAILBOX_DRAIN]

    private func drainMailbox() -> [QueuedWrite] {
        let drained = mailbox.withLock { state in exchange(&state, with: [:]) }
        return drained.values.sorted { lhs, rhs in
            lhs.request.lane == rhs.request.lane
                ? lhs.request.windowID < rhs.request.windowID
                : lhs.request.lane.rawValue > rhs.request.lane.rawValue
        }
    }

    // --- [PROCESS_WRITES]

    private func applyBatchForPID(_ pid: pid_t, entries: [QueuedWrite], workAreas: [DisplayFrame]) async -> [CGWindowID: FrameBatchReport.Outcome] {
        guard entries.contains(where: { entry in generations.isCurrent(windowID: entry.request.windowID, generation: entry.generation) }) else {
            return Dictionary(uniqueKeysWithValues: entries.map { entry in (entry.request.windowID, .skippedStale) })
        }
        do throws(DomainError<WindowServerReason>) {
            return try await FrameWriter.withSuspendedEnhancedUserInterface(
                for: pid,
                accessor: accessor,
                shouldSuspend: policy.suspendEnhancedUserInterface,
                isAssistiveTechnologyActive: isAssistiveTechnologyActive,
            ) { [self] () throws(DomainError<WindowServerReason>) -> [CGWindowID: FrameBatchReport.Outcome] in
                Dictionary(
                    uniqueKeysWithValues: entries.map { entry -> (CGWindowID, FrameBatchReport.Outcome) in
                        let windowID = entry.request.windowID
                        guard generations.isCurrent(windowID: windowID, generation: entry.generation) else {
                            return (windowID, .skippedStale)
                        }
                        let outcome = Result { () throws(DomainError<WindowServerReason>) in
                            try FrameWriter.writeAttributesAndVerify(
                                entry.request.targetFrame,
                                to: windowID,
                                pid: pid,
                                accessor: accessor,
                                mode: entry.request.mode ?? policy.mode,
                                verifyReadBack: policy.verifyReadBack,
                                tolerance: policy.readBackTolerance,
                                workAreas: workAreas,
                            )
                        }
                        return switch outcome {
                            case .success(let frame): (windowID, .applied(frame))
                            case .failure(let error): (windowID, .failure(error))
                        }
                    }
                )
            }
        } catch {
            return Dictionary(
                uniqueKeysWithValues: entries.map { entry in
                    let windowID = entry.request.windowID
                    return (windowID, generations.isCurrent(windowID: windowID, generation: entry.generation) ? .failure(error) : .skippedStale)
                }
            )
        }
    }
}
