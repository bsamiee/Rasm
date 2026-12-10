import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePathsCore
package import CoreGraphics
import Desktop
import Diagnostics
package import Encoding
import Files
import Foundation
import Host
import KeyLayout
import Processes
import Synchronization
import System
package import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    private struct ActionBatchOutcome: Sendable {
        let outcomes: [Result<ActionStep.StepOutcome, AutomationError>]
        let state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [AutomationError]
        let completionFailure: AutomationError?
    }

    package struct PerformedAction: Encodable, Sendable {
        struct Diagnosis: Encodable, Sendable {
            let usage: EncodedResult<ResourceUsage.Interval>
            let powerAssertions: EncodedResult<[String: [String]]>
            let load: EncodedResult<SystemLoad.Interval>
            let faults: EncodedResult<[LogEntry]>
        }

        let outcomes: [EncodedResult<ActionStep.StepOutcome>]
        let state: InstanceState
        let diagnosis: Diagnosis?
        let written: EncodedResult<[URL]>
        let pasteboard: EncodedResult<Pasteboard>?
        let frames: EncodedResult<[Recording.KeyFrame]>?
        let released: [AutomationError]
    }

    // --- [ACTING]

    @concurrent
    private nonisolated func act(
        _ steps: [ActionStep],
        stepping: @escaping @Sendable (_ index: Int) -> Void = { _ in },
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(AutomationError) -> ActionBatchOutcome {
        await setActive()
        return try await step {
            [self] () async throws(AutomationError) -> ActionBatchOutcome in
            let process: ProcessInstance = instance.process
            let started: Date = .now
            let began: (usage: Result<ResourceUsage, Errno>, load: Result<SystemLoad, HostError>) = (
                Result { () throws(Errno) in try ResourceUsage(of: process) },
                Result { () throws(HostError) in try SystemLoad() },
            )
            guard let source = CGEventSource(stateID: .privateState) else { throw AutomationError(subject: "private event source", reason: .refused) }
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Acting on process \(process.pid)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let keyboardType: CGEventSourceKeyboardType = source.keyboardType
            let typing: Bool = steps.contains { step in
                switch step.action {
                    case .set, .input(.key, _, _, _, _, _, _, _): true
                    case .arrange, .press, .select, .replace, .input: false
                }
            }
            let (frames, doubleClick, delay, interval, layoutResult):
                (
                    [CGDirectDisplayID: Duration],
                    Duration,
                    Duration,
                    Duration,
                    Result<@Sendable (Character, Set<Modifier>) -> [Stroke]?, AutomationError>,
                ) = await MainActor.run {
                    let displayFrames: [CGDirectDisplayID: Duration] = Dictionary(
                        NSScreen.screens.compactMap { (screen: NSScreen) -> (CGDirectDisplayID, Duration)? in
                            guard let display = screen.cgDirectDisplayID, screen.minimumRefreshInterval > 0 else { return nil }
                            return (display, Duration.seconds(screen.minimumRefreshInterval))
                        }
                    ) { first, _ in first }
                    let resolvedLayout: Result<@Sendable (Character, Set<Modifier>) -> [Stroke]?, AutomationError> =
                        if typing {
                            Result { () throws(KeyLayoutError) in try KeyboardLayout.current(keyboardType: keyboardType).strokes(typing:holding:) }
                                .mapError(AutomationError.init)
                        } else {
                            .success { _, _ in nil }
                        }
                    return (displayFrames, .seconds(NSEvent.doubleClickInterval), .seconds(NSEvent.keyRepeatDelay), .seconds(NSEvent.keyRepeatInterval), resolvedLayout)
                }
            let layout: @Sendable (Character, Set<Modifier>) -> [Stroke]? = try layoutResult.get()
            let environment: ActionStep.InputEnvironment = (
                layout: layout,
                frame: { (at: SIMD2<Double>?) throws(AutomationError) -> Duration in
                    let point: CGPoint
                    if let at {
                        point = CGPoint(x: at.x, y: at.y)
                    } else {
                        guard let cursor = CursorController(connection: self.connection).currentCursor()?.location else {
                            throw AutomationError(subject: "pointer location", reason: .absent)
                        }
                        point = cursor
                    }
                    var count: UInt32 = 0
                    let counted: CGError = unsafe CGGetDisplaysWithPoint(point, 0, nil, &count)
                    var displays: [CGDirectDisplayID] = Array(repeating: kCGNullDirectDisplay, count: Int(count))
                    let listed: CGError = unsafe counted == .success ? CGGetDisplaysWithPoint(point, count, &displays, nil) : counted
                    let refresh: Duration? = displays.compactMap { display in frames[display] }.max()
                    let subject = "input at \(SIMD2<Double>(point.x, point.y).coordinates)"
                    return switch (listed, count, refresh) {
                        case (.success, 0, _): throw AutomationError(subject: subject, reason: .outsideDisplays)
                        case (.success, _, .some(let refresh)): refresh
                        case (.success, _, .none): throw AutomationError(subject: "frame interval of \(subject)", reason: .absent)
                        case (let refused, _, _): throw AutomationError(refused, subject: subject)
                    }
                },
                doubleClick: doubleClick,
                keyRepeat: delay <= .zero || interval <= .zero ? nil : (delay: delay, interval: interval),
            )
            let clipboard: Int = await intern([Pasteboard.locator(of: .general)])[0]
            let held = Mutex([Input.Contact: ActionStep.HeldContact]())
            let catalog = WindowCatalog(connection: connection)
            let popUps = { () throws(AutomationError) -> [CGWindowID] in
                let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, of: process.pid, catalog: catalog)
                return rows.filter { row in row.layer >= CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number)
            }
            let executeStep = {
                (
                    step: ActionStep,
                    currentGenerator: SystemRandomNumberGenerator
                ) async -> Result<ActionStep.StepRun, AutomationError> in
                let exits: AsyncStream<Message> = await self.messages(replaying: false)
                return await Result { () async throws(AutomationError) in
                    try await Task.race(
                        { () async throws(AutomationError) in
                            try await step.run(on: self, clipboard: clipboard, environment: environment, held: held, generator: currentGenerator, clock: clock)
                        },
                        until: { () async -> Result<ActionStep.StepRun, AutomationError>? in
                            let exited = await exits.first { message in message[case: \.event]?.change.is(\.exited) == true }
                            guard exited != nil else { return nil }
                            return .failure(AutomationError(subject: self.instance.application.name, reason: .system(.noSuchProcess)))
                        },
                    )
                }
            }
            func runBatch(
                index: Int,
                remaining: ArraySlice<ActionStep>,
                previous: AsyncStream<Message>?,
                shown: [CGWindowID],
                opened: [[CGWindowID]],
                outcomes: [Result<ActionStep.StepOutcome, AutomationError>],
                generator: SystemRandomNumberGenerator,
            ) async -> (outcomes: [Result<ActionStep.StepOutcome, AutomationError>], opened: [[CGWindowID]], stopped: AutomationError?, generator: SystemRandomNumberGenerator) {
                guard let step = remaining.first else { return (outcomes, opened, nil, generator) }
                stepping(index)
                let events = await messages()
                let initialRun = await executeStep(step, generator)
                let notOpen: Bool = if case .failure(let failure) = initialRun, failure.reason.is(\.notOpen) { true } else { false }
                let reopened: Result<Bool, AutomationError>? =
                    if let previous, notOpen {
                        await Result { () async throws(AutomationError) -> Bool in
                            try await next({ change in change[case: \.opened].map { _ in () } }, in: previous, clock: clock) != nil
                        }
                    } else {
                        nil
                    }
                if case .failure(let failure) = reopened {
                    return (outcomes, opened, failure, generator)
                }
                let finalRun = if case .success(true) = reopened { await executeStep(step, generator) } else { initialRun }
                let (nextGenerator, outcome): (SystemRandomNumberGenerator, Result<ActionStep.StepOutcome, AutomationError>) =
                    switch finalRun {
                        case .success(let completed): (completed.generator, .success(completed.outcome))
                        case .failure(let failure): (generator, .failure(failure))
                    }
                let reason: AutomationError.Reason? = if case .arrange = step.action { nil } else { outcome[case: \.failure]?.reason }
                let ended: ActionStep.StepOutcome.Proof? =
                    switch (reason == .unansweredMayHaveRun, reason == .system(.noSuchProcess) || reason == .cancelled && process.hasExited) {
                        case (true, _): .unanswered
                        case (_, true): .exit
                        case (false, false): nil
                    }
                let recorded: Result<ActionStep.StepOutcome, AutomationError> =
                    ended.map { proof in .success(ActionStep.StepOutcome(proof: proof)) } ?? outcome
                let nextOutcomes = outcomes + [recorded]
                guard case .success(let delivery) = recorded, delivery.proof != .exit else {
                    return (nextOutcomes, opened, nil, nextGenerator)
                }
                switch Result(catching: { () throws(AutomationError) in try popUps() }) {
                    case .success(let after):
                        let added: [CGWindowID] = after.filter { number in !shown.contains(number) }
                        return await runBatch(
                            index: index + 1,
                            remaining: remaining.dropFirst(),
                            previous: events,
                            shown: after,
                            opened: opened + [added],
                            outcomes: nextOutcomes,
                            generator: nextGenerator,
                        )
                    case .failure(let error):
                        return (nextOutcomes, opened, error, nextGenerator)
                }
            }
            let initialPopUps = try popUps()
            let batch = await runBatch(index: 0, remaining: steps[...], previous: nil, shown: initialPopUps, opened: [], outcomes: [], generator: SystemRandomNumberGenerator())
            let released: [AutomationError] = await withTaskCancellationShield { () async -> [AutomationError] in
                let contacts: [Input.Contact: ActionStep.HeldContact] = held.withLock { contacts in exchange(&contacts, with: [:]) }
                func releaseAll(
                    _ remaining: ArraySlice<(key: Input.Contact, value: ActionStep.HeldContact)>,
                    releaseGenerator: SystemRandomNumberGenerator,
                    failures: [AutomationError],
                ) async -> [AutomationError] {
                    guard let entry = remaining.first else { return failures }
                    var localGenerator = releaseGenerator
                    let release = Input(contact: entry.key, path: entry.value.path, hold: .zero, modifiers: [], schedule: ActionStep.once, edges: [.up])
                    let posted: Result<AutomationError?, AutomationError> = await Result { () async throws(AutomationError) -> AutomationError? in
                        try await entry.value.route.post(
                            release.timeline(
                                doubleClick: environment.doubleClick,
                                keyRepeat: environment.keyRepeat,
                                frame: environment.frame,
                                layout: environment.layout,
                                clickState: entry.value.clickState,
                                using: &localGenerator,
                            ),
                            for: process.pid,
                            connection: connection,
                            timeout: messagingTimeout,
                            cursorRestore: true,
                            matching: { () async throws(AutomationError) in () },
                        ).restored
                    }
                    let nextFailures = failures + [posted[case: \.success] ?? posted[case: \.failure]].compactMap(\.self)
                    return await releaseAll(remaining.dropFirst(), releaseGenerator: localGenerator, failures: nextFailures)
                }
                return await releaseAll(Array(contacts)[...], releaseGenerator: batch.generator, failures: [])
            }
            let open: Result<Set<CGWindowID>, AutomationError> = if let stopped = batch.stopped { .failure(stopped) } else { Result { () throws(AutomationError) in try Set(popUps()) } }
            let annotatedOutcomes: [Result<ActionStep.StepOutcome, AutomationError>] =
                switch open {
                    case .success(let windows):
                        batch.outcomes.enumerated().map { index, result in
                            guard index < batch.opened.count, !batch.opened[index].isEmpty else { return result }
                            return result.map { outcome in
                                ActionStep.StepOutcome(
                                    proof: outcome.proof,
                                    frame: outcome.frame,
                                    route: outcome.route,
                                    tried: outcome.tried,
                                    activation: outcome.activation,
                                    popUps: batch.opened[index].map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !windows.contains(number)) },
                                    scrolled: outcome.scrolled,
                                    resolved: outcome.resolved,
                                    evidence: outcome.evidence,
                                    openedContainer: outcome.openedContainer,
                                    restored: outcome.restored,
                                )
                            }
                        }
                    case .failure:
                        batch.outcomes
                }
            let last: InstanceState = await update()
            let stalled: Bool = last[case: \.running].map { activity in activity.status != .responding } == true
            let missed: Bool = annotatedOutcomes.contains { outcome in outcome[case: \.success].map { delivery in delivery.proof == .unanswered } ?? true }
            let diagnosis: PerformedAction.Diagnosis? =
                if stalled || missed {
                    PerformedAction.Diagnosis(
                        usage: EncodedResult(began.usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                        powerAssertions: EncodedResult(Result { () throws(HostError) in try SystemSleep.assertions(of: process) }),
                        load: EncodedResult(began.load.flatMap { start in Result { () throws(HostError) in try SystemLoad.Interval(since: start) } }),
                        faults: EncodedResult(await faults(since: started)),
                    )
                } else {
                    nil
                }
            return ActionBatchOutcome(outcomes: annotatedOutcomes, state: last, diagnosis: diagnosis, released: released, completionFailure: open[case: \.failure])
        }
    }

    // --- [PERFORMING]

    package nonisolated func arrangeWindow(at ref: Int, _ arrangement: WindowArrangement, motion: ActionStep.WindowMotion = .immediate) async throws(AutomationError) -> CGRect {
        try LoginSession.require("arranging a window")
        let step = ActionStep(arranging: arrangement, at: ref, motion: motion)
        let batch = try await act([step])
        guard let frame = try batch.outcomes.first?.get().frame else { throw batch.completionFailure ?? AutomationError(subject: step.description, reason: .absent) }
        return frame
    }

    package nonisolated func perform(
        steps: [ActionStep],
        record: Recording.Options?,
    ) async throws(AutomationError) -> PerformedAction {
        try LoginSession.require("acting")
        let pid = instance.process.pid
        let changeCount: Int = NSPasteboard.general.changeCount
        let selectionBefore: String? = try Result { () throws(AutomationError) -> String? in
            try AXUIElement.application(for: pid).elements(.focusedUIElement).first?.value(.selectedText)?.text
        }
        .recover { error throws(AutomationError) in
            guard error.reason.is(\.notOpen) || error.reason.is(\.unanswered) || error.reason == .accessibility(AccessibilityStatus(.notImplemented)) else { throw error }
            return nil
        }
        .get()
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await ForegroundGrant.shared.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async in
                    guard let record else {
                        return (await Result { () async throws(AutomationError) in try await act(steps) }, Result<[Recording.KeyFrame], AutomationError>?.none, AutomationError?.none)
                    }
                    return await self.record(record.source, keyFrames: record.keyFrameLimit, longestSide: record.longestSide, runBodyOnStreamFailure: true) {
                        (began: @escaping @Sendable (Int) -> Void) async throws(AutomationError) in try await self.act(steps, stepping: began)
                    } as (Result<_, AutomationError>, Result<[Recording.KeyFrame], AutomationError>?, AutomationError?)
                },
            )
        }
        let (outcome, frames, unrestored) = hold.value.get()
        let acted = try outcome.get()
        if let completionFailure = acted.completionFailure { throw completionFailure }
        let copied: Result<Pasteboard, AutomationError>? =
            switch await Result(catching: { () async throws(AutomationError) -> Pasteboard? in try await Pasteboard(.general, since: changeCount, writer: pid, selectionBefore: selectionBefore) }) {
                case .success(let read): read.map { read in .success(read) }
                case .failure(let failure): .failure(failure)
            }
        return PerformedAction(
            outcomes: acted.outcomes.map(EncodedResult.init),
            state: acted.state,
            diagnosis: acted.diagnosis,
            written: EncodedResult(written),
            pasteboard: copied.map(EncodedResult.init),
            frames: frames.map(EncodedResult.init),
            released: acted.released + [unrestored, hold.released].compactMap(\.self),
        )
    }
}
