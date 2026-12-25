internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import System
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {
    func activateAndPromote(_ activation: InputRoute.WindowActivation, opened: Bool, seeing windowChanged: some AsyncSequence<Void, Never> & Sendable) async throws(AutomationError) -> AutomationError?
    {
        let pid = activation.pid
        let read: @Sendable () -> (focused: CGWindowID?, main: CGWindowID?, windows: [AXElementHandle]) = {
            let batch = AXUIElementCreateApplication(pid).attributeBatch([.focusedWindow, .mainWindow, .windows])
            let focused = batch.values[.focusedWindow]?.elements.first.map { id in batch.handles[id.rawValue] }?.drawingWindowID
            let main = batch.values[.mainWindow]?.elements.first.map { id in batch.handles[id.rawValue] }?.drawingWindowID
            let windows = (batch.values[.windows]?.elements ?? []).map { id in AXElementHandle(batch.handles[id.rawValue]) }
            return (focused, main, windows)
        }
        let settle = environment.policy.inputTiming.settle
        let initial = read()
        let active: (focused: CGWindowID?, main: CGWindowID?, windows: [AXElementHandle]) =
            switch (initial.focused == activation.window, opened && initial.focused == nil) {
            case (true, _), (false, false): initial
            case (false, true):
                await Task.withDeadline(environment.clock.now.advanced(by: settle), clock: environment.clock) { () async -> (focused: CGWindowID?, main: CGWindowID?, windows: [AXElementHandle])? in
                    await windowChanged.compactMap { _ -> (focused: CGWindowID?, main: CGWindowID?, windows: [AXElementHandle])? in
                        let state = read()
                        return state.focused != nil ? state : nil
                    }.first { _ in true }
                }.flatMap(\.self) ?? read()
            }
        try AutomationError.checkCancellation()
        let targetWindow: AXElementHandle? = active.focused == activation.window ? nil : active.windows.first { window in window.element.drawingWindowID == activation.window }
        let promotedChanges = targetWindow.map { _ in merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged)) }
        let promoted: AutomationError? = targetWindow.flatMap { window in
            switch Result(catching: { () throws(AutomationError) in try window.element.becomeMain() }) {
            case .success(let answer) where answer != .success && !answer.isAbsent: AutomationError(answer, process: pid, call: .action)
            case .success: nil
            case .failure(let failure): failure
            }
        }
        let awaiting =
            promoted == nil
            ? promotedChanges.flatMap { changes in
                let settled = read()
                return settled.focused != activation.window && settled.main != activation.window ? changes : nil
            } : nil
        switch awaiting {
        case let changes?:
            _ = await Task.withDeadline(environment.clock.now.advanced(by: settle), clock: environment.clock) { () async -> Bool in
                await changes.contains { _ in
                    let now = read()
                    return now.focused == activation.window || now.main == activation.window
                }
            }
        case nil: ()
        }
        return promoted
    }

    func requireKeyboardFocus(
        _ ref: Int, seeing events: AsyncStream<ApplicationSession.Message>, focusNotices: some AsyncSequence<Void, Never> & Sendable, windowNotices: some AsyncSequence<Void, Never> & Sendable,
        retryFocus: Bool
    ) async throws(AutomationError) {
        let focused = { @Sendable (writing: Bool) async throws(AutomationError) -> Bool in
            try await session.perform(on: ref) { element throws(AutomationError) in
                switch (writing, element) {
                case (true, let element?): _ = element.writeAttribute(.focused, value: true as NSNumber)
                case (false, _), (_, nil): ()
                }
                return try element?.acceptsKeyboardFocus() == true
            }
        }
        let reached = { @Sendable (canWrite: Bool) async throws(AutomationError) -> Bool in
            switch try await focused(false) {
            case true: true
            case false where canWrite: try await focused(true)
            case false: false
            }
        }
        let awaited: Bool =
            switch try await reached(retryFocus) {
            case true: true
            case false:
                try await Task.withDeadline(environment.clock.now.advanced(by: session.policy.messagingTimeout), clock: environment.clock) { () async throws(AutomationError) -> Bool in
                    let wakes = merge(
                        merge(
                            events.compactMap { message -> Result<Bool, AutomationError>? in
                                switch message {
                                case .event(let event) where event.change.is(\.focused): .success(false)
                                case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                                case .state(.exited): .failure(AutomationError.system(.noSuchProcess))
                                case .event, .state(.running), .observation: nil
                                }
                            }, focusNotices.map { _ in Result<Bool, AutomationError>.success(false) }), windowNotices.map { _ in Result<Bool, AutomationError>.success(true) })
                    return try await wakes.compactMap { wake async -> Result<Bool, AutomationError>? in
                        switch wake {
                        case .failure(let failure): .failure(failure)
                        case .success(let windowWake):
                            switch await Result(catching: { () async throws(AutomationError) in try await reached(windowWake && retryFocus) }) {
                            case .success(true): .success(true)
                            case .success(false): nil
                            case .failure(let failure): .failure(failure)
                            }
                        }
                    }.first { _ in true }?.get() ?? false
                } ?? false
            }
        switch try await awaited ? true : focused(false) {
        case true: ()
        case false: throw .readBack(nil)
        }
    }
}
