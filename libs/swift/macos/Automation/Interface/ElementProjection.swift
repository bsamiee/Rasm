internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Processes
internal import System
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum InterfaceCondition: Sendable {
    case focused
    case selected(Bool)
    case value(AttributeValue.Scalar)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func wait(for condition: InterfaceCondition, on reference: ElementReference, within deadline: Duration, clock: some Clock<Duration> = SuspendingClock()) async throws(AutomationError) {
        try requireOpen()
        let target = try element(reference)
        let (source, notices): (AXUIElement, [NSAccessibility.Notification]) =
            switch condition {
            case .focused: (applicationElement, [.focusedUIElementChanged])
            case .selected: (applicationElement, [.selectedChildrenChanged, .selectedRowsChanged, .selectedCellsChanged, .selectedColumnsChanged])
            case .value: (target, [.valueChanged])
            }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stopped = stopping.stream()
        let process = instance.process
        let observing = try AutomationError.catching { try AXObserverSession(pid: source.process ?? process.pid) { _, _, _ in continuation.yield() } }
        defer {
            continuation.finish()
            observing.invalidate()
        }
        let worker = try worker(for: source)
        let attribute: NSAccessibility.Attribute =
            switch condition {
            case .focused: .focused
            case .selected: .selected
            case .value: .value
            }
        let read = { @Sendable [self] () async throws(AutomationError) -> Bool in
            let observed = try await query(InterfaceQuery(root: .element(ref: reference), attributes: [attribute], limit: 1))
            return switch (observed.matches.first?.attributes.first?.observation, condition) {
            case (.value(let value), .focused): value.bool == true
            case (.value(let value), .selected(let selected)): value.bool == selected
            case (.value(let value), .value(let exact)): value.scalar == exact
            case (.protected, _): throw .secureField
            case (.refused(let raw), _):
                switch AXError(rawValue: raw) ?? .failure {
                case let absent where absent.isAbsent: false
                case let failure: throw .init(failure, process: process)
                }
            case (_, _): false
            }
        }
        let reached: Void? = try await Task.withDeadline(in: deadline, clock: clock) { () async throws(AutomationError) in
            try await Task.race { () async throws(AutomationError) in
                let answers = try await AutomationError.catching { try await worker.access(source) { element in notices.map { notice in observing.addNotification(notice, for: element) } } }
                switch (try await read(), answers.first { answer in answer != .success && answer != .notificationAlreadyRegistered }) {
                case (true, _): ()
                case (false, let refused?) where !answers.contains(where: { answer in answer == .success || answer == .notificationAlreadyRegistered }): throw .init(refused, process: process)
                case (false, _):
                    let first = await events.compactMap { _ async -> Result<Bool, AutomationError>? in
                        switch await Result(catching: read) {
                        case .success(false): nil
                        case let outcome: outcome
                        }
                    }.first { _ in true }
                    _ = try (first ?? .failure(Task.isCancelled ? .cancelled : .system(.noSuchProcess))).get()
                }
            } against: {
                _ = await stopped.first { _ in true }
                return .failure(Task.isCancelled ? .cancelled : .system(.noSuchProcess))
            }
        }
        switch reached {
        case .some: ()
        case nil: throw .unanswered
        }
    }

    public func text<Value: Sendable>(_ projection: AccessibilityElement.Projection<Value>, on reference: ElementReference) async throws(AutomationError) -> Value? {
        try requireOpen()
        let target = try scopedElement(reference)
        let read = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility) { element throws(WindowServerError) -> (secure: Bool, value: Value?) in
                let secure = try element.attributes([.subrole, .containsProtectedContent]).isProtected()
                return (secure, try secure ? nil : element.WindowServer::value(projection))
            }
        }
        try requireOpen()
        return switch read.secure {
        case true: throw .secureField
        case false: read.value
        }
    }

    public func cell(column: Int, row: Int, in table: ElementReference) async throws(AutomationError) -> ElementReference? {
        try requireOpen()
        let target = try scopedElement(table)
        let related = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility) { element throws(WindowServerError) in try element.WindowServer::value(.cell(column: column, row: row)) }
        }
        try requireOpen()
        let reference = related.flatMap(bind)
        pruneHandles()
        return reference
    }
}
