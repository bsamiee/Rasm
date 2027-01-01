internal import AppKit
internal import Concurrency
internal import Containers
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

enum DropAnswer: Equatable, Sendable {
    case silent
    case open
    case refusing
    case settled(accepted: Bool)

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
        case (_, .failure(let failure)) where failure.endsBatch: confirmed
        case (.silent, _), (.open, _), (.refusing, .failure): confirmed
        case (.refusing, .success), (.settled(accepted: false), _): .failure(.dropRefused)
        case (.settled(accepted: true), .failure(let failure)): .success(.init(proof: .accepted, observationFailure: failure.afterDrop))
        case (.settled(accepted: true), .success(let outcome)) where [.unanswered, .posted, .delivered].contains(outcome.proof):
            .success(
                outcome.with { accepted in
                    accepted.proof = .accepted
                    accepted.tried.removeAll { $0.failure == .noChangeSeen }
                    accepted.observationFailure = accepted.observationFailure?.afterDrop
                })
        case (.settled(accepted: true), .success): confirmed
        }
    }
}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AutomationError { fileprivate var afterDrop: Self? { Self(errors.filter { $0 != .noChangeSeen }) } }

extension ActionStep.Delivery {
    func answered(
        by notices: AsyncStream<DragNotice>?, through route: InputRoute.Kind, _ confirm: () async throws(AutomationError) -> ActionStep.StepOutcome
    ) async -> Result<ActionStep.StepOutcome, AutomationError> {
        switch notices {
        case nil: return await Result(catching: confirm)
        case let notices?:
            return await withTaskGroup(of: DropAnswer.self) { group in
                let ended = Deferred<Void, Never>()
                group.addImmediateTask {
                    defer { ended.resolve() }
                    var events = notices.makeAsyncIterator()
                    var answer = DropAnswer.silent
                    while !Task.isCancelled, let notice = await events.next() {
                        answer = answer.hearing(notice)
                        switch answer {
                        case .settled: return answer
                        case .silent, .open, .refusing: continue
                        }
                    }
                    return answer
                }
                let confirmed = await Result(catching: confirm)
                let remaining = ended.isResolved || Task.isCancelled || confirmed.failure?.endsBatch == true ? .zero : environment.policy.inputTiming.settle
                _ = await Task.withDeadline(in: remaining, clock: environment.clock) { await ended.outcome() }
                group.cancelAll()
                let result = await (group.next() ?? .silent).deciding(confirmed)
                return switch result {
                case .failure(.dropRefused):
                    .success(
                        .init(proof: .unanswered, tried: [.init(route: route, failure: .dropRefused)], observationFailure: (confirmed.failure ?? confirmed.success?.observationFailure)?.afterDrop))
                default: result
                }
            }
        }
    }
}
