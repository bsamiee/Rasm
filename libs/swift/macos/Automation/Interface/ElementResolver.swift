internal import Errors
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import Processes
internal import System
internal import Tagged
internal import Trust
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    var isRemoteWebContent: Bool { actualProcess != process }

    func drawingWindow(using rows: [WindowRecord]) -> CGWindowID? {
        drawingWindowID.map { number in
            switch (actualProcess, process) {
            case let (answering?, process?) where answering != process:
                rows.first { row in row.id == number && row.title != nil }.flatMap { drawing in
                    let twins: [CGWindowID: WindowRecord] = rows.filter { row in row.bounds == drawing.bounds && row.title == drawing.title }.keyed(by: \.id)
                    return twins.count == 2 && twins[number]?.ownerPID == answering ? twins.values.first { row in row.id != number } : nil
                }.flatMap { twin in
                    twin.ownerPID != answering && twin.ownerPID == (Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: answering) })[case: \.success] ?? process)
                        ? twin.id : nil
                } ?? number
            case (_, _): number
            }
        }
    }

    func element() throws(DomainError<AutomationReason>) -> (element: AccessibilityElement, handles: [AXUIElement]) {
        var handles: [AXUIElement] = [self]
        let read = element(0) { handle in
            handles.append(handle)
            return AccessibilityElement.ID(rawValue: handles.count - 1)
        }
        return (try answered(read.answer, read.element, reading: "element") ?? read.element, handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> AttributeValue? {
        let read = rawAttribute(attribute)
        return try answered(read.answer, read.value, reading: attribute.rawValue).flatMap { raw in AttributeValue(raw) { _ in nil } }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let read = rawAttribute(attribute)
        return Self.listed(try answered(read.answer, read.value, reading: attribute.rawValue))
    }

    func elements(_ attribute: NSAccessibility.Attribute, in window: Range<Int>) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        var total: CFIndex = 0
        var values: CFArray?
        let counted: AXError = unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &total)
        let shown: CFIndex = try answered(counted, total, reading: attribute.rawValue) ?? 0
        let answer: AXError = unsafe window.lowerBound < shown ? AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, window.lowerBound, window.count, &values) : .noValue
        return Self.listed(try answered(answer, values, reading: attribute.rawValue))
    }

    func elements(matching keys: [NSAccessibilitySearchKey], containing text: String?, visibleOnly: Bool) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let predicate: [String: Any?] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchResultsLimitKey: UInt32.max, kAXVisibleOnlyKey: visibleOnly, NSAccessibilitySearchTextKey: text
        ]
        return Self.listed(try parameterized(.uiElementsForSearchPredicateParameterizedAttribute, predicate.compactMapValues(\.self) as CFDictionary))
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? {
        let read = (self as AXUIElement).parameterized(attribute, parameter) as (answer: AXError, value: CFTypeRef?)
        return try answered(read.answer, read.value, reading: attribute.rawValue)
    }

    func readParameterizedAttributes() throws(DomainError<AutomationReason>) -> Set<NSAccessibility.ParameterizedAttribute> {
        let read = parameterizedAttributes()
        return try answered(read.answer, read.attributes, reading: "parameterized attributes") ?? []
    }

    func offers(_ action: NSAccessibility.Action) throws(DomainError<AutomationReason>) -> Bool {
        let read = actions()
        return try answered(read.answer, read.actions, reading: "actions")?.contains(action) == true
    }

    func runs(of read: AccessibilityElement, interning intern: (AXUIElement) -> AccessibilityElement.ID) throws(DomainError<AutomationReason>) -> [Control.Run] {
        let offered: Set<NSAccessibility.ParameterizedAttribute> = try read.subrole == .secureTextField ? [] : readParameterizedAttributes()
        let ranged: CFRange? = read.values[.visibleCharacterRange]?.range.flatMap { range in
            range.length > 0 && offered.contains(.attributedStringForRange) ? CFRange(location: range.location, length: range.length) : nil
        }
        let indexed: Set<NSAccessibility.ParameterizedAttribute> = ranged == nil ? [] : offered
        let start: Int = ranged?.location ?? 0
        let source: CFTypeRef? =
            switch (ranged, offered.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange])) {
            case (let range?, _): try AXValue.encode(range).flatMap { (span: AXValue) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.attributedStringForRange, span) }
            case (nil, true):
                try parameterized(.textMarkerRangeForUIElement, self).flatMap { (whole: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? in
                    try parameterized(.attributedStringForTextMarkerRange, whole)
                }
            case (nil, false): nil
            }
        return try (source as? NSAttributedString).flatMap { styled in styled.length > 0 ? styled : nil }.map { (styled: NSAttributedString) throws(DomainError<AutomationReason>) -> [Control.Run] in
            let line = { [self] (index: Int) throws(DomainError<AutomationReason>) -> Int? in
                try parameterized(.lineForIndex, index as NSNumber).flatMap { raw in (raw as? NSNumber)?.intValue }.flatMap { line in line == NSNotFound ? nil : line }
            }
            let ends: (first: Int?, last: Int?) = try indexed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? (line(start), line(start + styled.length - 1)) : (nil, nil)
            let following: [Int] =
                switch ends {
                case let (first?, last?) where first < last: Array(first + 1...last)
                case (_, _): []
                }
            let breaks: [Int] = try following.map { (line: Int) throws(DomainError<AutomationReason>) -> Int? in
                try parameterized(.rangeForLine, line as NSNumber).flatMap { value in AttributeValue(value, interning: { _ in nil })?.range.map { range in range.location - start } }
            }.compactMap(\.self)
            let run = { (index: Int) -> (range: NSRange, attributes: [NSAttributedString.Key: Any]) in
                var effective = NSRange()
                let attributes = unsafe styled.attributes(at: index, effectiveRange: &effective)
                return (effective, attributes)
            }
            let pieces = sequence(first: run(0)) { prior in NSMaxRange(prior.range) < styled.length ? run(NSMaxRange(prior.range)) : nil }.flatMap { segment in
                let attributes: [String: AttributeValue] = Dictionary(
                    uniqueKeysWithValues: segment.attributes.compactMap { key, value in AttributeValue(value as CFTypeRef, interning: intern).map { decoded in (key.rawValue, decoded) } })
                let cuts: [Int] = [segment.range.location] + breaks.filter { cut in segment.range.location < cut && cut < NSMaxRange(segment.range) } + [NSMaxRange(segment.range)]
                return cuts.adjacentPairs().map { lower, upper in (range: NSRange(location: lower, length: upper - lower), attributes: attributes) }
            }
            return try pieces.map { piece throws(DomainError<AutomationReason>) in
                let bounds = CFRange(location: start + piece.range.location, length: piece.range.length)
                let frame: CFTypeRef? =
                    try indexed.contains(.boundsForRange)
                    ? AXValue.encode(bounds).flatMap { (boxed: AXValue) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.boundsForRange, boxed) } : nil
                return Control.Run(
                    range: Control.TextRange(location: bounds.location, length: bounds.length), text: styled.attributedSubstring(from: piece.range).string, attributes: piece.attributes,
                    frame: frame.flatMap { value in AttributeValue(value, interning: { _ in nil })?.rect }.flatMap { rect in rect.isEmpty ? nil : rect })
            }
        } ?? []
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> Bool {
        let status = isSettable(attribute)
        return switch status.answer {
        case .success: status.settable
        case .noValue, .attributeUnsupported: false
        case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func scroll(to goal: Double) throws(DomainError<AutomationReason>) -> Double? {
        switch writeAttribute(.value, value: goal as NSNumber) {
        case .success: try value(.value)?.number
        case let answer: throw .init(answer, subject: "scroll bar of \(diagnosticName)", process: process, call: .action)
        }
    }

    func failure(_ error: AXError, reading attribute: String) -> DomainError<AutomationReason> {
        DomainError<AutomationReason>(
            error, subject: process.flatMap(ProcessInstance.name(of:)).map { application in "\(attribute) of \(application)" } ?? attribute, process: process,
            statusSubject: "\(attribute) of \(diagnosticName)")
    }

    func answered<Value>(_ answer: AXError, _ value: Value?, reading attribute: String) throws(DomainError<AutomationReason>) -> Value? {
        switch answer {
        case .success: value
        case .cannotComplete, .apiDisabled: throw failure(answer, reading: attribute)
        default: nil
        }
    }

    private static func listed(_ payload: CFTypeRef?) -> [AXUIElement] {
        (payload as? [AnyObject]).map { items in items.compactMap(Self.decode) } ?? payload.flatMap(Self.decode).map { element in [element] } ?? []
    }
}
