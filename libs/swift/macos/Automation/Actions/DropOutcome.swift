internal import AppKit
internal import Concurrency
internal import Containers
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

enum DropOutcome: Equatable, Sendable {
    case unreported
    case dragging
    case disallowed
    case concluded(accepted: Bool)

    var isConcluded: Bool {
        switch self {
        case .concluded: true
        case .unreported, .dragging, .disallowed: false
        }
    }

    func receiving(_ notification: DragNotification) -> Self {
        switch (self, notification) {
        case (.concluded, _): self
        case (_, .accepted): .concluded(accepted: true)
        case (_, .refused), (.disallowed, .ended): .concluded(accepted: false)
        case (_, .disallowed): .disallowed
        case (_, .began), (_, .allowed), (.unreported, .ended), (.dragging, .ended): .dragging
        }
    }

    func resolving(_ confirmed: Result<ActionStep.StepOutcome, AutomationError>) -> Result<ActionStep.StepOutcome, AutomationError> {
        switch (self, confirmed) {
        case (_, .failure(let failure)) where failure.endsBatch: confirmed
        case (.unreported, _), (.dragging, _), (.disallowed, .failure): confirmed
        case (.disallowed, .success), (.concluded(accepted: false), _): .failure(.dropRefused)
        case (.concluded(accepted: true), .failure(let failure)): .success(.init(proof: .accepted, observationFailure: failure.afterDrop))
        case (.concluded(accepted: true), .success(let outcome)) where [.unanswered, .posted, .delivered].contains(outcome.proof):
            .success(
                outcome.with { accepted in
                    accepted.proof = .accepted
                    accepted.tried.removeAll { $0.failure == .noChangeSeen }
                    accepted.observationFailure = accepted.observationFailure?.afterDrop
                })
        case (.concluded(accepted: true), .success): confirmed
        }
    }
}

enum DragNotification: Sendable {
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
    func confirmingDrop(
        reportedBy notifications: AsyncStream<DragNotification>?, through route: InputRoute.Kind, _ confirm: () async throws(AutomationError) -> ActionStep.StepOutcome
    ) async -> Result<ActionStep.StepOutcome, AutomationError> {
        switch notifications {
        case nil: return await Result(catching: confirm)
        case let notifications?:
            return await withTaskGroup(of: DropOutcome.self) { group in
                let ended = Deferred<Void, Never>()
                group.addImmediateTask {
                    defer { ended.resolve() }
                    var received = notifications.makeAsyncIterator()
                    var outcome = DropOutcome.unreported
                    while !Task.isCancelled, !outcome.isConcluded, let notification = await received.next() { outcome = outcome.receiving(notification) }
                    return outcome
                }
                let confirmed = await Result(catching: confirm)
                let remaining = ended.isResolved || Task.isCancelled || confirmed.failure?.endsBatch == true ? .zero : environment.policy.inputTiming.settle
                _ = await Task.withDeadline(in: remaining, clock: environment.clock) { await ended.outcome() }
                group.cancelAll()
                return await (group.next() ?? .unreported).resolving(confirmed).flatMapError { failure in
                    let refused = ActionStep.StepOutcome(
                        proof: .unanswered, tried: [.init(route: route, failure: .dropRefused)], observationFailure: (confirmed.failure ?? confirmed.success?.observationFailure)?.afterDrop)
                    return failure == .dropRefused ? .success(refused) : .failure(failure)
                }
            }
        }
    }
}
