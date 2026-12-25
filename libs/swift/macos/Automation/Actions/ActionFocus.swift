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
        let accessibility = session.accessibility
        let read: @Sendable () async -> (focused: CGWindowID?, main: CGWindowID?, target: AXElementHandle?) = {
            do throws(AutomationError) {
                return try await accessibility.ask(AXUIElementCreateApplication(pid)) { application in
                    let read = application.attributes([.focusedWindow, .mainWindow, .windows])
                    let target = read.elements(.windows).first { window in window.drawingWindowID == activation.window }
                    return (read.elements(.focusedWindow).first?.drawingWindowID, read.elements(.mainWindow).first?.drawingWindowID, target.map(AXElementHandle.init))
                }
            } catch { return (nil, nil, nil) }
        }
        let settle = environment.policy.inputTiming.settle
        let initial = await read()
        let isOpening = opened && initial.focused == nil
        let appeared: (focused: CGWindowID?, main: CGWindowID?, target: AXElementHandle?)? =
            isOpening
            ? await Task.withDeadline(in: settle, clock: environment.clock) { () async -> (focused: CGWindowID?, main: CGWindowID?, target: AXElementHandle?)? in
                await windowChanged.compactMap { _ async -> (focused: CGWindowID?, main: CGWindowID?, target: AXElementHandle?)? in
                    let state = await read()
                    return state.focused != nil ? state : nil
                }.first { _ in true }
            }.flatMap(\.self) : nil
        let active = isOpening && appeared == nil ? await read() : appeared ?? initial
        try AutomationError.checkCancellation()
        let targetWindow = active.focused == activation.window ? nil : active.target
        let promotedChanges = targetWindow.map { _ in merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged)) }
        let promoted: AutomationError? =
            switch targetWindow {
            case nil: nil
            case let window?:
                switch await Result(catching: { () async throws(AutomationError) in try await accessibility.ask(window.element) { window throws(AutomationError) in try window.becomeMain() } }) {
                case .success(let answer) where answer != .success && !answer.isAbsent: AutomationError(answer, process: pid, call: .action)
                case .success: nil
                case .failure(let failure): failure
                }
            }
        let settled = promoted == nil && targetWindow != nil ? await read() : active
        let awaiting = promoted == nil && settled.focused != activation.window && settled.main != activation.window ? promotedChanges : nil
        switch awaiting {
        case let changes?:
            _ = await Task.withDeadline(in: settle, clock: environment.clock) { () async -> Bool in
                await changes.contains { _ async in
                    let now = await read()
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
                try await Task.withDeadline(in: session.policy.messagingTimeout, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                    let wakes = merge(
                        merge(
                            events.compactMap { message -> Result<Bool, AutomationError>? in
                                switch message {
                                case .event(let event) where event.change.focused != nil: .success(false)
                                case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                                case .state(.exited): .failure(AutomationError.system(.noSuchProcess))
                                case .event, .signal, .state(.running), .observation: nil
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
