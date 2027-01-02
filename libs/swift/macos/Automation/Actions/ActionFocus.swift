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
    func activateAndPromote(
        _ activation: InputRoute.WindowActivation, activating activate: (@Sendable (InputRoute.WindowActivation, Bool) throws(AutomationError) -> Void)?
    ) async throws(AutomationError) {
        let application = try AutomationError.catching { try session.accessibility.application(activation.process) }
        let changes = session.channels.signals(of: .focusedWindowChanged).map { _ in Result<Void, AutomationError>.success(()) }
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
            try activate?(activation, true)
            try await promote(activation.window.id, of: application)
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
            merge(session.channels.signals(of: .focusedUIElementChanged), session.channels.signals(of: .selectedTextChanged), session.channels.signals(of: .valueChanged)),
            merge(session.channels.signals(of: .focusedWindowChanged), session.channels.signals(of: .mainWindowChanged)))
        let events = session.channels.live.stream().compactMap { message -> Result<Void, AutomationError>? in
            switch message {
            case .event(let event): event.change.focused.map { _ in .success(()) }
            case .failure(let failure), .state(.failed(let failure)): .failure(failure)
            case .state(.exited): .failure(.system(.noSuchProcess))
            case .state(.running), .signal, .observation: nil
            }
        }
        let changes = merge(events, notices.map { _ in Result<Void, AutomationError>.success(()) })
        let budget = session.policy.limits.ancestors
        try await requireFocus(
            after: changes, within: session.policy.requests.messagingTimeout, failure: .readBack(nil),
            reading: { () async throws(AutomationError) in try await element.acceptsKeyboardFocus(within: budget) })
    }

    private func promote(_ number: CGWindowID, of application: Element) async throws(AutomationError) {
        do throws(AccessibilityError) {
            let target = try await execution.isAccessible ? application.window(seeking: [number]) : nil
            try await target?.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                try AccessibilityError.require(raw.isSettable(.main), .unsupported)
                try AccessibilityError.checkCancellation()
                try raw.set(.main, to: .bool(value: true))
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
        try AccessibilityError.require(found != nil || failure == nil, failure ?? .absent)
        return found
    }

    @discardableResult func requestKeyboardFocus(_ isRequested: Bool = true, within budget: Int) async throws(AutomationError) -> Bool {
        do throws(AccessibilityError) {
            switch owner {
            case _ where !isRequested: return false
            case nil where try await self.focused.isWritable(): try await self.focused(assign: true)
            case .some where try await self.selectedTextRange.isWritable():
                try await access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                    let current = try raw.observation(of: .selectedTextRange).requiredValue()
                    try AccessibilityError.checkCancellation()
                    try raw.set(.selectedTextRange, to: .characterRange(current.characterRange.required()))
                }
            case nil, .some: return false
            }
            return true
        } catch where error.isUnsupportedWrite { return false } catch .unansweredMayHaveRun {
            let isAccepted = try await acceptsKeyboardFocus(within: budget)
            try AutomationError.require(isAccepted, .unansweredMayHaveRun)
            return isAccepted
        } catch { throw AutomationError(error) }
    }

    func acceptsKeyboardFocus(within budget: Int) async throws(AutomationError) -> Bool {
        try await AutomationError.catching {
            let receiver = try process.required(or: .notOpen)
            let logical = owner ?? receiver
            switch try await focusedElement(of: logical, receivedBy: receiver) {
            case nil:
                let reported: Result<Bool, AccessibilityError> = try await observations(\.focused)
                return try reported.observedValue == true
            case let focused? where focused == self: return true
            case let focused?:
                let own = try await observations(\.focused, \.window, \.editableAncestor)
                let held = try await focused.observations(\.role, \.window, \.editableAncestor)
                let (editable, parent, role) = try (own.2.observedValue, held.2.observedValue, held.0.observedValue)
                let isSurface = role == .window || role?.isTransientSurface == true
                let window = try isSurface ? focused : held.1.observedValue
                let isEditing = focused == editable || parent == self || editable != nil && parent == editable
                switch window {
                case _ where isEditing: return true
                case _ where try await focused.hasAncestor(self, within: budget): return true
                case _ where try own.0.observedValue != true: return false
                case _ where try await hasAncestor(focused, within: budget): return true
                case let surface? where surface.applicationProcess == logical:
                    let isPresented = try await isSurface ? role?.isTransientSurface == true : surface.role().isTransientSurface
                    let host = try own.1.observedValue
                    return switch host {
                    case let host? where isPresented: try await surface.hasAncestor(host, within: budget)
                    case .some, nil: false
                    }
                case .some, nil: return false
                }
            }
        }
    }

    private func focusedElement(of logical: ProcessInstance, receivedBy receiver: ProcessInstance) async throws(any Error) -> Element? {
        let local = try await client.application(logical).observations(\.focusedUIElement, retryingOmissions: true).observedValue
        let responsible = try local == nil && receiver == logical ? ProcessInstance.responsible(for: logical.pid) : logical.pid
        let fallback: Element? =
            switch (local, responsible) {
            case (.some, _): nil
            case (nil, _) where receiver != logical: try client.application(receiver)
            case (nil, logical.pid): nil
            case (nil, let pid): try client.application(pid: pid)
            }
        switch local {
        case let local?: return local
        case nil: return try await fallback?.observations(\.focusedUIElement, retryingOmissions: true).observedValue
        }
    }

    private func hasAncestor(_ target: Element, within budget: Int) async throws(AccessibilityError) -> Bool {
        try await firstAncestor(reading: .init(attributes: [.parent]), budget: budget) { ancestor in ancestor.id == target ? true : nil } ?? false
    }
}

extension NSAccessibility.Role { var isTransientSurface: Bool { [.sheet, .popover, .drawer].contains(self) } }

extension Result where Failure == AccessibilityError {
    var observedValue: Success? {
        get throws(AccessibilityError) {
            switch self {
            case .success(let value): value
            case .failure(let error) where error.isAbsent && error != .missing: nil
            case .failure(let error): throw error
            }
        }
    }
}
