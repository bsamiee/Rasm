internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Encoding
internal import Foundation
internal import Concurrency
internal import Processes
internal import System
public import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public enum InterfaceCondition: Sendable {
    case focused
    case selected(Bool)
    case value(AttributeValue.Scalar)
}

public struct TextProjection<Value: Sendable>: Sendable {
    let name: NSAccessibility.ParameterizedAttribute
    let read: @Sendable (AXUIElement) -> (answer: AXError, value: Value?)

    private init<Parameter: Sendable>(_ attribute: AXParameterizedAttribute<Parameter, Value>, _ parameter: Parameter) {
        name = attribute.name
        read = { element in element.parameterized(attribute, parameter) }
    }

    public static func line(containing index: Int) -> Self where Value == Int { Self(.lineForIndex, index) }

    public static func range(ofLine line: Int) -> Self where Value == Range<Int> { Self(.rangeForLine, line) }

    public static func string(in range: Range<Int>) -> Self where Value == String { Self(.stringForRange, range) }

    public static func bounds(of range: Range<Int>) -> Self where Value == CGRect { Self(.boundsForRange, range) }
}

extension AXParameterizedAttribute where Parameter == Int {
    static var lineForIndex: AXParameterizedAttribute<Int, Int> {
        .init(.lineForIndex, encoding: Self.index, decoding: { raw in AttributeValue.decode(raw)?.integer.flatMap { line in Self.index(line).map { _ in line } } })
    }

    static var rangeForLine: AXParameterizedAttribute<Int, Range<Int>> {
        .init(.rangeForLine, encoding: Self.index, decoding: { raw in AttributeValue.decode(raw)?.range.map { range in range.location..<(range.location + range.length) } })
    }

    private static func index(_ number: Int) -> CFTypeRef? { number >= 0 && number != NSNotFound ? number as NSNumber : nil }
}

extension AXParameterizedAttribute where Parameter == Range<Int> {
    static var boundsForRange: AXParameterizedAttribute<Range<Int>, CGRect> { .init(.boundsForRange, encoding: Self.range, decoding: { raw in AttributeValue.decode(raw)?.rect }) }

    static var stringForRange: AXParameterizedAttribute<Range<Int>, String> {
        .init(NSAccessibility.ParameterizedAttribute(rawValue: kAXStringForRangeParameterizedAttribute), encoding: Self.range, decoding: { raw in raw as? String })
    }

    static var attributedStringForRange: AXParameterizedAttribute<Range<Int>, NSAttributedString> {
        .init(.attributedStringForRange, encoding: Self.range, decoding: { raw in raw as? NSAttributedString })
    }

    private static func range(_ span: Range<Int>) -> CFTypeRef? { span.lowerBound >= 0 && span.upperBound != NSNotFound ? AXValue.encode(CFRange(location: span.lowerBound, length: span.count)) : nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public func wait(
        for condition: InterfaceCondition, on reference: ElementReference, within deadline: Duration, clock: some Clock<Duration> = SuspendingClock()
    ) async throws(DomainError<AutomationReason>) {
        try requireOpen()
        let target = try element(reference)
        let (source, notice): (AXUIElement, NSAccessibility.Notification) =
            switch condition {
            case .focused: (applicationElement, .focusedUIElementChanged)
            case .selected: (applicationElement, .selectedChildrenChanged)
            case .value: (target, .valueChanged)
            }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stopped = stopping.stream()
        let process = instance.process
        let clockStart = clock.now
        let observing = try DomainError<AutomationReason>.catching { try AXObserverSession(pid: source.process ?? process.pid) { _, _, _ in continuation.yield() } }
        defer {
            continuation.finish()
            observing.invalidate()
        }
        let worker = try worker(for: source)
        let subject = notice.rawValue
        let expired = DomainError<AutomationReason>(subject: subject, reason: .unanswered)
        let registering = clock.now.duration(to: clockStart.advanced(by: deadline))
        let status: AXError = try await Task.withTimeout(registering, expired: expired, clock: clock) { () async throws(DomainError<AutomationReason>) in
            let opening = await worker.access(source) { element in observing.addNotification(notice, for: element) }
            return try DomainError<AutomationReason>.catching { try opening.value(for: process.pid) }
        }
        let attribute: NSAccessibility.Attribute =
            switch condition {
            case .focused: .focused
            case .selected: .selected
            case .value: .value
            }
        let read = { @Sendable [self] () async throws(DomainError<AutomationReason>) -> Bool in
            let observed = try await query(.init(root: .element(ref: reference), relation: .root, attributes: [attribute], limit: 1))
            return switch (observed.matches.first?.attributes.first?.observation, condition) {
            case (.value(let value), .focused): value.bool == true
            case (.value(let value), .selected(let selected)): value.bool == selected
            case (.value(let value), .value(let exact)): value.scalar == exact
            case (.protected, _): throw .init(subject: notice.rawValue, reason: .secureField)
            case (.refused(let raw), _) where raw != AXError.noValue.rawValue && raw != AXError.attributeUnsupported.rawValue:
                throw .init(AXError(rawValue: raw) ?? .failure, subject: notice.rawValue, process: process)
            case (_, _): false
            }
        }
        let current = try await read()
        let remaining = clock.now.duration(to: clockStart.advanced(by: deadline))
        switch (current, status, remaining > .zero) {
        case (true, _, _): break
        case (false, .success, true), (false, .notificationAlreadyRegistered, true):
            try await Task.withTimeout(remaining, expired: expired, clock: clock) { () async throws(DomainError<AutomationReason>) in
                try await Task.race { () async throws(DomainError<AutomationReason>) in
                    let first = await events.compactMap { _ async -> Result<Bool, DomainError<AutomationReason>>? in
                        switch await Result(catching: read) {
                        case .success(false): nil
                        case let outcome: outcome
                        }
                    }.first { _ in true }
                    _ = try (first ?? .failure(.init(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess)))).get()
                } against: { () async throws(DomainError<AutomationReason>) in
                    _ = await stopped.first { _ in true }
                    throw .init(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
                }
            }
        case (false, .success, false), (false, .notificationAlreadyRegistered, false): throw .init(subject: subject, reason: .unanswered)
        case (false, let refused, _): throw .init(refused, subject: subject, process: process)
        }
    }

    public func text<Value: Sendable>(_ projection: TextProjection<Value>, on reference: ElementReference) async throws(DomainError<AutomationReason>) -> Value? {
        try requireOpen()
        let target = try element(reference)
        let worker = try worker(for: target)
        let subject = projection.name.rawValue
        let result = await worker.access(target) { element -> Result<(answer: AXError, value: Value?), DomainError<AutomationReason>> in
            let role: (answer: AXError, value: AttributeValue?) = element.value(.subrole)
            return switch (role.answer, role.value?.text) {
            case (.success, let subrole?) where subrole == NSAccessibility.Subrole.secureTextField.rawValue: .failure(.init(subject: subject, reason: .secureField))
            case (.success, _), (.noValue, _), (.attributeUnsupported, _): .success(projection.read(element))
            case (let refused, _): .failure(element.failure(refused, reading: NSAccessibility.Attribute.subrole.rawValue))
            }
        }
        try requireOpen()
        let textResult = try DomainError<AutomationReason>.catching { try result.value(for: instance.process.pid) }
        let shown = try textResult.get()
        return try target.answered(shown.answer, shown.value, reading: subject)
    }

    public func cell(column: Int, row: Int, in table: ElementReference) async throws(DomainError<AutomationReason>) -> ElementReference? {
        try requireOpen()
        let target = try element(table)
        let worker = try worker(for: target)
        let cell = AXParameterizedAttribute<(Int, Int), AXUIElement>(
            NSAccessibility.ParameterizedAttribute(rawValue: kAXCellForColumnAndRowParameterizedAttribute),
            encoding: { column, row in column >= 0 && row >= 0 && column != NSNotFound && row != NSNotFound ? [column as NSNumber, row as NSNumber] as CFArray : nil }, decoding: AXUIElement.decode)
        let result = await worker.access(target) { element -> (answer: AXError, value: AXUIElement?) in element.parameterized(cell, (column, row)) }
        try requireOpen()
        let shown = try DomainError<AutomationReason>.catching { try result.value(for: instance.process.pid) }
        let related = try target.answered(shown.answer, shown.value, reading: cell.name.rawValue)
        return related.flatMap(bind)
    }
}
