internal import AppKit
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

enum DragNotice: Sendable {
    case began
    case ended
    case allowed
    case disallowed
    case accepted
    case refused

    static let notifications: [NSAccessibility.Notification: Self] = [
        .NSAccessibilityDraggingSourceDragBegan: .began, .NSAccessibilityDraggingSourceDragEnded: .ended, .NSAccessibilityDraggingDestinationDropAllowed: .allowed,
        .NSAccessibilityDraggingDestinationDropNotAllowed: .disallowed, .NSAccessibilityDraggingDestinationDragAccepted: .accepted, .NSAccessibilityDraggingDestinationDragNotAccepted: .refused
    ]
}

enum DropAnswer: Equatable, Sendable {
    case silent
    case open
    case refusing
    case settled(accepted: Bool)

    var isSettled: Bool {
        switch self {
        case .settled: true
        case .silent, .open, .refusing: false
        }
    }

    func hearing(_ notice: DragNotice) -> Self {
        switch (self, notice) {
        case (.settled, _): self
        case (_, .accepted): .settled(accepted: true)
        case (_, .refused), (.refusing, .ended): .settled(accepted: false)
        case (_, .disallowed): .refusing
        case (_, .began), (_, .allowed), (.silent, .ended), (.open, .ended): .open
        }
    }

    func deciding(_ confirmed: Result<ActionStep.StepOutcome, AutomationError>) -> Result<ActionStep.StepOutcome, AutomationError> {
        switch (self, confirmed) {
        case (_, .failure), (.silent, _), (.open, _): confirmed
        case (.refusing, .success), (.settled(accepted: false), .success): .failure(.dropRefused)
        case (.settled(accepted: true), .success(let outcome)) where [.unanswered, .posted, .delivered].contains(outcome.proof):
            .success(
                outcome.with { accepted in
                    accepted.proof = .accepted
                    accepted.tried.removeAll { $0.failure == .noChangeSeen }
                    accepted.observationFailure = AutomationError(accepted.observationFailure?.errors.filter { $0 != .noChangeSeen } ?? [])
                })
        case (.settled(accepted: true), .success): confirmed
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {
    func answered(by notices: AsyncStream<DragNotice>?, _ confirm: () async throws(AutomationError) -> ActionStep.StepOutcome) async throws(AutomationError) -> ActionStep.StepOutcome {
        switch notices {
        case nil: return try await confirm()
        case let notices?:
            let heard = Mutex(DropAnswer.silent)
            let listening = Task.immediate {
                _ = await notices.first { notice in
                    heard.withLock { answer in
                        answer = answer.hearing(notice)
                        return answer.isSettled
                    }
                }
            }
            let confirmed = await Result(catching: confirm)
            switch heard.withLock(\.self) {
            case .silent, .open, .refusing:
                _ = await Task.withDeadline(in: environment.policy.inputTiming.settle, clock: environment.clock) { () async -> Void in
                    await withTaskCancellationHandler {
                        await listening.value
                    } onCancel: {
                        listening.cancel()
                    }
                }
            case .settled: ()
            }
            listening.cancel()
            await listening.value
            return try heard.withLock(\.self).deciding(confirmed).get()
        }
    }
}
