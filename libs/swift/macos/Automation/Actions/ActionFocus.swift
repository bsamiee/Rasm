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
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {

    // --- [WINDOW_FOCUS]

    func activateAndPromote(_ activation: InputRoute.WindowActivation, opened: Bool) async throws(AutomationError) {
        let application = try AutomationError.catching { try session.accessibility.application(activation.process) }
        let changes = session.notices(of: .focusedWindowChanged).map { _ in Result<Void, AutomationError>.success(()) }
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
        try AutomationError.checkCancellation()
        switch try await focused() {
        case true: return
        case false where !opened: try AutomationError.catching { try activation.serial.postWindowActivation(windowID: activation.window.id, receiver: activation.pid, active: true) }
        case false: break
        }
        let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
        do throws(AccessibilityError) {
            switch allowed.contains(.accessibility) {
            case true:
                let target = try await application.window(seeking: [activation.window.id])
                try await target?.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                    let main = try raw.value(.main).map { value throws(AccessibilityError) in try value.flag.required() }
                    switch main {
                    case true?: break
                    case _ where try raw.isSettable(.main): try raw.set(.main, to: .bool(value: true))
                    default: break
                    }
                }
            case false: break
            }
        } catch where error.unsupportedWrite {} catch { throw AutomationError(error) }
        let failure = AutomationError.undelivered(routes: [.init(route: .focused, failure: .readBack(nil))])
        try await requireFocus(after: changes, within: environment.policy.inputTiming.settle, failure: failure, reading: focused)
    }

    // --- [KEYBOARD_FOCUS]

    func requireKeyboardWindow(_ host: WindowRecord, receiving drawing: WindowRecord, through kind: InputRoute.Kind) async throws(AutomationError) {
        let process = session.instance.process
        let windows = try AutomationError.catching { try session.connection.windows(.onscreen, reading: [.title]) }
        switch (windows[id: host.id], windows[id: drawing.id]) {
        case (let current?, let receiving?) where host.sameOwner(as: current) && drawing.sameOwner(as: receiving) && current.serves(process.pid): break
        default: throw .notOpen(nearest: nil)
        }
        let focused = try await AutomationError.catching { try await session.applicationRoot.keyboardWindow(host.id, among: windows, by: process.pid) }
        switch focused?.drawing {
        case drawing.id?: return
        default: throw .undelivered(routes: [.init(route: kind, failure: .readBack(nil))])
        }
    }

    func requireKeyboardFocus(_ element: Element) async throws(AutomationError) {
        let notices = merge(
            merge(session.notices(of: .focusedUIElementChanged), session.notices(of: .selectedTextChanged)),
            merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged)))
        let events = session.live.stream().compactMap { message -> Result<Void, AutomationError>? in
            switch message {
            case .event(let event) where event.change.focused != nil: .success(())
            case .failure(let failure), .state(.failed(let failure)): .failure(failure)
            case .state(.exited): .failure(.system(.noSuchProcess))
            default: nil
            }
        }
        let changes = merge(events, notices.map { _ in Result<Void, AutomationError>.success(()) })
        try await requireFocus(after: changes, within: session.policy.messagingTimeout, failure: .readBack(nil)) { () async throws(AutomationError) in
            try await element.acceptsKeyboardFocus(within: session.policy.lineageLimit)
        }
    }

    private func requireFocus(
        after changes: some AsyncSequence<Result<Void, AutomationError>, Never> & Sendable, within limit: Duration, failure: AutomationError, reading focused: @escaping @Sendable () async throws(AutomationError) -> Bool
    ) async throws(AutomationError) {
        switch try await focused() {
        case true: return
        case false:
            let observed = try await Task.withDeadline(in: limit, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                let answers = changes.map { change async -> Result<Bool, AutomationError> in
                    switch change {
                    case .failure(let reason): .failure(reason)
                    case .success: await Result(catching: focused)
                    }
                }
                return try await answers.first { $0 != .success(false) }?.get() ?? false
            }
            try AutomationError.checkCancellation()
            switch observed {
            case true?: return
            case _ where try await focused(): return
            default: throw failure
            }
        }
    }
}

extension Element {
    func requestKeyboardFocus(within budget: Int) async throws(AutomationError) -> Bool {
        do throws(AccessibilityError) {
            switch owner {
            case nil where try await self.focused.writable(): try await self.focused(assign: true, priority: .high)
            case .some where try await self.selectedTextRange.writable():
                try await access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                    let current = try raw.observation(of: .selectedTextRange).requiredValue(process: raw.process)
                    try raw.set(.selectedTextRange, to: .characterRange(current.characterRange.required()))
                }
            default: return false
            }
            return true
        } catch where error.unsupportedWrite { return false } catch where error.cause == .unansweredMayHaveRun {
            return switch try await acceptsKeyboardFocus(within: budget) {
            case true: true
            case false: throw .unansweredMayHaveRun
            }
        } catch { throw AutomationError(error) }
    }

    func window(seeking numbers: Set<CGWindowID>) async throws(AccessibilityError) -> Element? {
        let (focusReply, mainReply, windows) = try await observations(\.focusedWindow, \.mainWindow, \.windows, retryingOmissions: true)
        let held = try [focusReply.observedValue, mainReply.observedValue].compactMap(\.self)
        let candidates = try OrderedSet((windows.observedValue ?? []) + held)
        let request = ElementSnapshotRequest(attributes: [], details: [.window])
        let reads = await client.snapshots(candidates.map { ($0, request) })
        return reads.compactMap { $0[case: \.success] }.first { $0.window.map(numbers.contains) == true }?.id
    }

    func acceptsKeyboardFocus(within budget: Int) async throws(AutomationError) -> Bool {
        try await AutomationError.catching {
            let receiver: ProcessInstance =
                switch process {
                case let process?: process
                case nil: throw AccessibilityError.notOpen
                }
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
                let window: Element? =
                    switch try held.0.observedValue {
                    case .window?, .sheet?, .drawer?, .popover?: focused
                    default: try held.1.observedValue
                    }
                let editing = focused == editable || parent == self || editable != nil && parent == editable
                switch (editing, window) {
                case (true, _): return true
                case _ where try await focused.hasAncestor(self, within: budget): return true
                case _ where try own.0.observedValue != true: return false
                case _ where try await hasAncestor(focused, within: budget): return true
                case (_, let surface?) where (surface.owner ?? surface.process) == logical:
                    let host = try own.1.observedValue
                    switch (try await surface.role(), host) {
                    case (.sheet, let host?), (.popover, let host?), (.drawer, let host?): return try await surface.hasAncestor(host, within: budget)
                    default: return false
                    }
                default: return false
                }
            }
        }
    }

    private func hasAncestor(_ target: Element, within budget: Int) async throws(AccessibilityError) -> Bool {
        let found = try await traverse(through: .parent, budget: budget).firstReading { event throws(AccessibilityError) -> Bool? in
            switch event {
            case .element(let element, _) where element == target: true
            case .element: nil
            case .failure(_, let error): throw error
            case .limit(let limit): throw .incomplete(limit)
            }
        }
        return found ?? false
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
