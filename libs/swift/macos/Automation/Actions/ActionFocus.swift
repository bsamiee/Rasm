internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {

    // --- [WINDOW_FOCUS]

    func activateAndPromote(_ activation: InputRoute.WindowActivation, opened: Bool, seeing windowChanged: some AsyncSequence<Void, Never> & Sendable) async throws(AutomationError) -> AutomationError?
    {
        let application = try AutomationError.catching { try session.accessibility.application(activation.process) }
        let read = { @Sendable () async throws(AutomationError) in try await AutomationError.catching { try await application.windowFocus(seeking: [activation.window]) } }
        let settle = environment.policy.inputTiming.settle
        let initial = try await read()
        let isOpening = opened && initial.focused == nil
        let active =
            switch isOpening {
            case true:
                switch await Task.withDeadline(
                    in: settle, clock: environment.clock,
                    { () async -> (focused: CGWindowID?, main: CGWindowID?, target: Element?)? in await windowChanged.compactMap { _ async in try? await read() }.first { $0.focused != nil } })
                {
                case let appeared??: appeared
                default: try await read()
                }
            case false: initial
            }
        try AutomationError.checkCancellation()
        let targetWindow: Element? =
            switch InputRoute.Kind.allowed(from: step.from, through: environment.policy.through).contains(.accessibility) && active.focused != activation.window {
            case true: active.target
            case false: nil
            }
        let promotedChanges = targetWindow.map { _ in merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged)) }
        do throws(AccessibilityError) {
            try await targetWindow?.access(priority: .high, call: .action) { window throws(AccessibilityError) in
                let main = try window.value(.main).map { value throws(AccessibilityError) in try value.flag.required() }
                switch main {
                case true?: ()
                case _ where try window.isSettable(.main): try window.set(.main, to: .bool(value: true))
                default: ()
                }
            }
        } catch where error.unsupportedWrite {} catch { return AutomationError(error) }
        switch promotedChanges {
        case let changes?:
            let settled = try await read()
            switch (settled.focused, settled.main) {
            case (activation.window?, _), (_, activation.window?): return nil
            default: ()
            }
            _ = await Task.withDeadline(in: settle, clock: environment.clock) { () async -> Bool in
                await changes.contains { _ async in
                    let now = try? await read()
                    return now?.focused == activation.window || now?.main == activation.window
                }
            }
        case nil: ()
        }
        return nil
    }

    // --- [KEYBOARD_FOCUS]

    func requireKeyboardFocus(_ element: Element, seeing events: AsyncStream<ApplicationSession.Message>, notices: some AsyncSequence<Void, Never> & Sendable) async throws(AutomationError) {
        let focused = { @Sendable () async throws(AutomationError) in try await element.acceptsKeyboardFocus(within: session.policy.lineageLimit) }
        switch try await focused() {
        case true: return
        case false:
            let observed = try await Task.withDeadline(in: session.policy.messagingTimeout, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                let changes = events.compactMap { message -> Result<Void, AutomationError>? in
                    switch message {
                    case .event(let event) where event.change.focused != nil: .success(())
                    case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                    case .state(.exited): .failure(.system(.noSuchProcess))
                    case .event, .signal, .state(.running), .observation: nil
                    }
                }
                let wakes = merge(changes, notices.map { _ in Result<Void, AutomationError>.success(()) })
                let answers = wakes.map { wake async -> Result<Bool, AutomationError> in
                    switch wake {
                    case .failure(let failure): .failure(failure)
                    case .success: await Result(catching: focused)
                    }
                }
                return try await answers.first { $0 != .success(false) }?.get() ?? false
            }
            switch observed {
            case true?: return
            case _ where try await focused(): return
            default: throw .readBack(nil)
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

    func windowFocus(seeking numbers: Set<CGWindowID>) async throws(AccessibilityError) -> (focused: CGWindowID?, main: CGWindowID?, target: Element?) {
        let (focusReply, mainReply, windows) = try await observations(\.focusedWindow, \.mainWindow, \.windows, retryingOmissions: true)
        let focused = try focusReply.observedValue
        let main = try mainReply.observedValue
        let listed = try windows.observedValue ?? []
        let held = [focused, main].compactMap(\.self)
        let request = ElementSnapshotRequest(attributes: [], details: [.window])
        let candidates = OrderedSet(listed + held)
        let reads = await client.snapshots(candidates.map { ($0, request) })
        let found = reads.compactMap { $0[case: \.success] }
        let target = found.first { $0.window.map(numbers.contains) == true }?.id
        func number(of element: Element?) throws(AccessibilityError) -> CGWindowID? {
            try element.flatMap(candidates.firstIndex(of:)).flatMap { index throws(AccessibilityError) in
                let snapshot = try reads[index].get()
                return try snapshot.metadata.window.required(or: .missing).get()
            }
        }
        return try (number(of: focused), number(of: main), target)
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
                    case .window?: focused
                    default: try held.1.observedValue
                    }
                let current = try await own.1.observedValue?.reportedWindow
                let other = try await window?.reportedWindow
                let editing = focused == editable || parent == self || editable != nil && parent == editable
                return switch (current, window, other) {
                case _ where editing: true
                case _ where try await focused.hasAncestor(self, within: budget): true
                case _ where try own.0.observedValue != true: false
                case (let current?, let window?, let other?) where current != other: try await window.subrole() != .standardWindow
                default: try await hasAncestor(focused, within: budget)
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
