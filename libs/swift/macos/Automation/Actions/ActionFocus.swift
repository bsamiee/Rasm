internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {
    func activateAndPromote(_ activation: InputRoute.WindowActivation, opened: Bool) async throws(AutomationError) {
        let application = try AutomationError.catching { try session.accessibility.application(activation.process) }
        let changes = session.channels.notices(of: .focusedWindowChanged).map { _ in Result<Void, AutomationError>.success(()) }
        @Sendable func focused() async throws(AutomationError) -> Bool {
            try await AutomationError.catching {
                let key = try await application.observations(\.focusedWindow, retryingOmissions: true).observedValue?.reportedWindow
                switch key {
                case activation.window.id?: return true
                case let child?:
                    let current = try session.connection.window(id: child, reading: [])
                    return current?.parentID == activation.window.id && current?.serves(activation.pid) == true
                case nil: return false
                }
            }
        }
        let failure = AutomationError.undelivered(routes: [.init(route: .focused, failure: .readBack(nil))])
        try await requireFocus(after: changes, within: environment.policy.inputTiming.settle, failure: failure, reading: focused) { () async throws(AutomationError) in
            try await promote(activation, application: application, opened: opened)
        }
    }

    func requireKeyboardWindow(_ host: WindowRecord, receiving drawing: WindowRecord, through kind: InputRoute.Kind) async throws(AutomationError) {
        let process = session.instance.process
        let windows = try AutomationError.catching { try session.connection.windows(.onscreen, reading: [.title]) }
        let isCurrent = windows[id: host.id].map { host.sameOwner(as: $0) && $0.serves(process.pid) } == true && windows[id: drawing.id].map(drawing.sameOwner) == true
        try AutomationError.require(isCurrent, .notOpen(nearest: nil))
        let focused = try await AutomationError.catching { try await session.applicationRoot.keyboardWindow(host.id, among: windows, by: process.pid) }
        try AutomationError.require(focused?.drawing == drawing.id, .undelivered(routes: [.init(route: kind, failure: .readBack(nil))]))
    }

    func requireKeyboardFocus(_ element: Element) async throws(AutomationError) {
        let notices = merge(
            merge(session.channels.notices(of: .focusedUIElementChanged), session.channels.notices(of: .selectedTextChanged), session.channels.notices(of: .valueChanged)),
            merge(session.channels.notices(of: .focusedWindowChanged), session.channels.notices(of: .mainWindowChanged)))
        let events = session.channels.live.stream().compactMap { message -> Result<Void, AutomationError>? in
            switch message {
            case .event(let event) where event.change.focused != nil: .success(())
            case .failure(let failure), .state(.failed(let failure)): .failure(failure)
            case .state(.exited): .failure(.system(.noSuchProcess))
            default: nil
            }
        }
        let changes = merge(events, notices.map { _ in Result<Void, AutomationError>.success(()) })
        let budget = session.policy.limits.lineage
        try await requireFocus(
            after: changes, within: session.policy.timing.messaging, failure: .readBack(nil), reading: { () async throws(AutomationError) in try await element.acceptsKeyboardFocus(within: budget) })
    }

    private func promote(_ activation: InputRoute.WindowActivation, application: Element, opened: Bool) async throws(AutomationError) {
        let number = activation.window.id
        try AutomationError.checkCancellation()
        _ = try AutomationError.catching { try (opened ? nil : activation.serial)?.postWindowActivation(windowID: number, receiver: activation.pid, active: true) }
        do throws(AccessibilityError) {
            let target = try await execution.isAccessible ? application.window(seeking: [number]) : nil
            try await target?.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                switch try raw.value(.main).map({ value throws(AccessibilityError) in try value.flag.required() }) {
                case .some(true): ()
                case .some, nil:
                    try AccessibilityError.require(raw.isSettable(.main), .unsupported)
                    try AccessibilityError.checkCancellation()
                    try raw.set(.main, to: .bool(value: true))
                }
            }
        } catch where error.isUnsupportedWrite {} catch { throw AutomationError(error) }
    }

    private func requireFocus(
        after changes: some AsyncSequence<Result<Void, AutomationError>, Never> & Sendable, within limit: Duration, failure: AutomationError,
        reading focused: @escaping @Sendable () async throws(AutomationError) -> Bool, promoting promote: () async throws(AutomationError) -> Void = {}
    ) async throws(AutomationError) {
        try AutomationError.checkCancellation()
        let deadline = environment.clock.now.advanced(by: limit)
        func settled() async throws(AutomationError) -> Bool {
            try AutomationError.checkCancellation()
            try AutomationError.require(environment.clock.now < deadline, failure)
            try await promote()
            try AutomationError.checkCancellation()
            let observed = try await Task.withDeadline(at: deadline, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                let answers = changes.map { change async -> Result<Bool, AutomationError> in
                    switch change {
                    case .failure(let reason): .failure(reason)
                    case .success: await Result(catching: focused)
                    }
                }
                return try await answers.first { $0 != .success(false) }?.get() ?? false
            }
            try AutomationError.checkCancellation()
            return try await observed == true ? true : focused()
        }
        let isFocused = try await focused() ? true : settled()
        try AutomationError.checkCancellation()
        try AutomationError.require(isFocused, failure)
    }
}

extension Element {
    func window(seeking numbers: Set<CGWindowID>) async throws(AccessibilityError) -> Element? {
        let listed = try await snapshot(.init(attributes: [.windows, .focusedWindow, .mainWindow], retryingOmissions: true)).windowCandidates
        let reads = await client.snapshots(listed.elements.map { ($0, ElementSnapshotRequest(attributes: [], details: [.window])) })
        let found = reads.lazy.compactMap { $0.success }.first { read in read.window.map(numbers.contains) == true }?.id
        let failure = reads.lazy.compactMap { $0.failure ?? $0.success?.metadata.window?.failure }.first ?? listed.failures.first
        switch (found, failure) {
        case (nil, let failure?): throw failure
        default: return found
        }
    }

    func requestKeyboardFocus(within budget: Int) async throws(AutomationError) -> Bool {
        do throws(AccessibilityError) {
            switch owner {
            case nil where try await self.focused.isWritable(): try await self.focused(assign: true, priority: .high)
            case .some where try await self.selectedTextRange.isWritable():
                try await access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                    let current = try raw.observation(of: .selectedTextRange).requiredValue()
                    try AccessibilityError.checkCancellation()
                    try raw.set(.selectedTextRange, to: .characterRange(current.characterRange.required()))
                }
            default: return false
            }
            return true
        } catch where error.isUnsupportedWrite { return false } catch where error.cause == .unansweredMayHaveRun {
            let isAccepted = try await acceptsKeyboardFocus(within: budget)
            try AutomationError.require(isAccepted, .unansweredMayHaveRun)
            return isAccepted
        } catch { throw AutomationError(error) }
    }

    func acceptsKeyboardFocus(within budget: Int) async throws(AutomationError) -> Bool {
        try await AutomationError.catching {
            let receiver = try process.required(or: .notOpen)
            let logical = owner ?? receiver
            let local = try await client.application(logical).observations(\.focusedUIElement, retryingOmissions: true).observedValue
            let fallback: Element? =
                switch local {
                case .some: nil
                case nil where receiver != logical: try client.application(receiver)
                case nil:
                    switch try ProcessInstance.responsible(for: logical.pid) {
                    case logical.pid: nil
                    case let pid: try client.application(pid: pid)
                    }
                }
            let remote = try await fallback?.observations(\.focusedUIElement, retryingOmissions: true).observedValue
            switch local ?? remote {
            case let target? where target == self: return true
            case nil:
                let reply: Result<Bool, AccessibilityError> = try await observations(\.focused)
                return try reply.observedValue == true
            case let focused?:
                let own = try await observations(\.focused, \.window, \.editableAncestor)
                let held = try await focused.observations(\.role, \.window, \.editableAncestor)
                let editable = try own.2.observedValue
                let parent = try held.2.observedValue
                let role = try held.0.observedValue
                let window: Element? =
                    switch role {
                    case .window?, .sheet?, .drawer?, .popover?: focused
                    default: try held.1.observedValue
                    }
                let editing = focused == editable || parent == self || editable != nil && parent == editable
                switch (editing, window) {
                case (true, _): return true
                case _ where try await focused.hasAncestor(self, within: budget): return true
                case _ where try own.0.observedValue != true: return false
                case _ where try await hasAncestor(focused, within: budget): return true
                case (_, let surface?) where surface.applicationProcess == logical:
                    let host = try own.1.observedValue
                    let surfaceRole =
                        switch role {
                        case let role? where surface == focused: role
                        default: try await surface.role()
                        }
                    switch (surfaceRole, host) {
                    case (.sheet, let host?), (.popover, let host?), (.drawer, let host?): return try await surface.hasAncestor(host, within: budget)
                    default: return false
                    }
                default: return false
                }
            }
        }
    }

    private func hasAncestor(_ target: Element, within budget: Int) async throws(AccessibilityError) -> Bool {
        try await firstAncestor(reading: .init(attributes: [.parent]), budget: budget) { ancestor in ancestor.id == target ? true : nil } ?? false
    }
}

extension Result where Failure == AccessibilityError {
    var observedValue: Success? {
        get throws(AccessibilityError) {
            switch self {
            case .success(let value): value
            case .failure(let error) where error.isAbsent && error.cause != .missing: nil
            case .failure(let error): throw error
            }
        }
    }
}
