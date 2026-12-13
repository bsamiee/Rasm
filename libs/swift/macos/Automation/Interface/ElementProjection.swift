internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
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
    public func wait(for condition: InterfaceCondition, on reference: ElementReference, within deadline: Duration, clock: some Clock<Duration> = SuspendingClock()) async throws(AutomationError) {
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
        let observing = try AutomationError.catching { try AXObserverSession(pid: source.process ?? process.pid) { _, _, _ in continuation.yield() } }
        defer {
            continuation.finish()
            observing.invalidate()
        }
        let worker = try worker(for: source)
        let subject = notice.rawValue
        let attribute: NSAccessibility.Attribute =
            switch condition {
            case .focused: .focused
            case .selected: .selected
            case .value: .value
            }
        let read = { @Sendable [self] () async throws(AutomationError) -> Bool in
            let observed = try await query(.init(root: .element(ref: reference), relation: .root, attributes: [attribute], limit: 1))
            return switch (observed.matches.first?.attributes.first?.observation, condition) {
            case (.value(let value), .focused): value.bool == true
            case (.value(let value), .selected(let selected)): value.bool == selected
            case (.value(let value), .value(let exact)): value.scalar == exact
            case (.protected, _): throw .init(subject: notice.rawValue, reason: .secureField)
            case (.refused(let raw), _):
                switch AXError(rawValue: raw) ?? .failure {
                case .noValue, .attributeUnsupported: false
                case let failure: throw .init(failure, subject: notice.rawValue, process: process)
                }
            case (_, _): false
            }
        }
        let reached: Void? = try await Task.withDeadline(clockStart.advanced(by: deadline), clock: clock) { () async throws(AutomationError) in
            try await Task.race { () async throws(AutomationError) in
                let opening = await worker.access(source) { element in observing.addNotification(notice, for: element) }
                let status = try AutomationError.catching { try opening.value(for: process.pid) }
                switch (try await read(), status) {
                case (true, _): break
                case (false, .success), (false, .notificationAlreadyRegistered):
                    let first = await events.compactMap { _ async -> Result<Bool, AutomationError>? in
                        switch await Result(catching: read) {
                        case .success(false): nil
                        case let outcome: outcome
                        }
                    }.first { _ in true }
                    _ = try (first ?? .failure(.init(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess)))).get()
                case (false, let refused): throw .init(refused, subject: subject, process: process)
                }
            } against: { () async throws(AutomationError) in
                _ = await stopped.first { _ in true }
                throw .init(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
            }
        }
        switch reached {
        case .some: break
        case nil: throw .init(subject: subject, reason: .unanswered)
        }
    }

    public func text<Value: Sendable>(_ projection: TextProjection<Value>, on reference: ElementReference) async throws(AutomationError) -> Value? {
        try requireOpen()
        let target = try scopedElement(reference)
        let subject = projection.name.rawValue
        let result = try await AutomationError.catching {
            try await target.read(in: instance.process, via: axWorkers) { element -> Result<Value?, AutomationError> in
                let role: (answer: AXError, value: AttributeValue?) = element.value(.subrole)
                return switch (role.answer, role.value?.text) {
                case (.success, let subrole?) where subrole == NSAccessibility.Subrole.secureTextField.rawValue: .failure(.init(subject: subject, reason: .secureField))
                case (.success, nil): .failure(.init(subject: NSAccessibility.Attribute.subrole.rawValue, reason: .absent))
                case (.success, .some), (.noValue, _), (.attributeUnsupported, _):
                    Result { () throws(AutomationError) in
                        let shown = projection.read(element)
                        return try element.answered(shown.answer, shown.value, reading: subject)
                    }
                case (let refused, _): .failure(element.failure(refused, reading: NSAccessibility.Attribute.subrole.rawValue))
                }
            }
        }
        try requireOpen()
        return try result.get()
    }

    public func cell(column: Int, row: Int, in table: ElementReference) async throws(AutomationError) -> ElementReference? {
        try requireOpen()
        let target = try scopedElement(table)
        let cell = AXParameterizedAttribute<(Int, Int), AXUIElement>(
            NSAccessibility.ParameterizedAttribute(rawValue: kAXCellForColumnAndRowParameterizedAttribute),
            encoding: { column, row in column >= 0 && row >= 0 && column != NSNotFound && row != NSNotFound ? [column as NSNumber, row as NSNumber] as CFArray : nil }, decoding: AXUIElement.decode)
        let result = try await AutomationError.catching {
            try await target.read(in: instance.process, via: axWorkers) { element -> Result<AXUIElement?, AutomationError> in
                Result { () throws(AutomationError) in
                    let shown = element.parameterized(cell, (column, row))
                    return try element.answered(shown.answer, shown.value, reading: cell.name.rawValue)
                }
            }
        }
        try requireOpen()
        let related = try result.get()
        let reference = related.flatMap(bind)
        pruneHandles()
        return reference
    }
}
