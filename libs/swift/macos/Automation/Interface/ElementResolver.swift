internal import Errors
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Foundation
internal import Processes
internal import System
internal import Trust
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    static func application(for process: pid_t) -> AXUIElement {
        AXUIElementCreateApplication(process)
    }

    var isRemoteWebContent: Bool {
        actualProcess != process
    }

    func parentElement() throws(DomainError<AutomationReason>) -> AXUIElement? {
        let result = rawAttribute(.parent)
        return try answered(result.answer, result.value, reading: NSAccessibility.Attribute.parent.rawValue).flatMap(Self.decode)
    }

    func drawingWindow(using windows: [WindowRecord]) -> CGWindowID? {
        guard let drawing = drawingWindowID else { return nil }
        return resolveWindow(drawing: drawing, in: windows)
    }

    private func resolveWindow(drawing number: CGWindowID, in rows: [WindowRecord]) -> CGWindowID {
        guard let answering = actualProcess, let process, answering != process else { return number }
        let served: pid_t =
            switch Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: answering) }) {
                case .success(let responsible): responsible
                case .failure: process
            }
        guard served != answering,
            let drawing = rows.first(where: { row in row.id == number }),
            let title = drawing.title
        else { return number }
        let twins = rows.filter { row in (row.ownerPID == answering || row.ownerPID == served) && row.bounds == drawing.bounds && row.title == title }
        let candidates: [pid_t: Set<CGWindowID>] = Dictionary(grouping: twins, by: \.ownerPID).mapValues { matches in Set(matches.map(\.id)) }
        guard candidates[answering] == [number], let servedSet = candidates[served], servedSet.count == 1, let match = servedSet.first else {
            return number
        }
        let owners: [CGWindowID: pid_t] = [number: answering, match: served]
        let consistent: Bool = rows.allSatisfy { row in
            owners[row.id].map { owner in row.ownerPID == owner } ?? (row.bounds != drawing.bounds || row.title != title)
        }
        return consistent ? match : number
    }

    func element() throws(DomainError<AutomationReason>) -> (element: AccessibilityElement, handles: [AXUIElement]) {
        var handles: [AXUIElement] = [self]
        let read = element(0) { handle in
            handles.append(handle)
            return handles.count - 1
        }
        let built = try answered(read.answer, read.element, reading: "element") ?? read.element
        return (built, handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> AttributeValue? {
        let result = rawAttribute(attribute)
        let payload = try answered(result.answer, result.value, reading: attribute.rawValue)
        return payload.flatMap { raw in AttributeValue(raw) { _ in nil } }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let result = rawAttribute(attribute)
        guard let payload = try answered(result.answer, result.value, reading: attribute.rawValue) else { return [] }
        return (payload as? [AnyObject]).map { items in items.compactMap(Self.decode) } ?? Self.decode(payload).map { element in [element] } ?? []
    }

    func elements(_ attribute: NSAccessibility.Attribute, in window: Range<Int>) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        var total: CFIndex = 0
        let counted: AXError = unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &total)
        let validated = try answered(counted, total, reading: attribute.rawValue)
        guard let validated, window.lowerBound < validated else { return [] }
        var listed: CFArray?
        let answer: AXError = unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, window.lowerBound, window.count, &listed)
        let payload = try answered(answer, listed, reading: attribute.rawValue)
        return ((payload as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? {
        let result = (self as AXUIElement).parameterized(attribute, parameter) as (answer: AXError, value: CFTypeRef?)
        return try answered(result.answer, result.value, reading: attribute.rawValue)
    }

    func readParameterizedAttributes() throws(DomainError<AutomationReason>) -> Set<NSAccessibility.ParameterizedAttribute> {
        let result = parameterizedAttributes()
        return try answered(result.answer, result.attributes, reading: "parameterized attributes") ?? []
    }

    func elements(matching keys: [NSAccessibilitySearchKey], containing text: String?, visibleOnly: Bool) throws(DomainError<AutomationReason>) -> [AXUIElement] {
        let stated: [String: Any] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue),
            NSAccessibilitySearchResultsLimitKey: UInt32.max,
            kAXVisibleOnlyKey: visibleOnly,
        ]
        let predicate: [String: Any] = stated.merging(text.map { text in [NSAccessibilitySearchTextKey: text] } ?? [:]) { first, _ in first }
        let found: CFTypeRef? = try parameterized(.uiElementsForSearchPredicateParameterizedAttribute, predicate as CFDictionary)
        return ((found as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func runs(of read: AccessibilityElement, interning intern: (AXUIElement) -> Int) throws(DomainError<AutomationReason>) -> [Control.Run] {
        guard read.subrole != .secureTextField else { return [] }
        let listed = try readParameterizedAttributes()
        let visible: CFRange? = read.values[.visibleCharacterRange]?.range.flatMap { range in
            range.length > 0 ? CFRange(location: range.location, length: range.length) : nil
        }
        let source: (start: Int, styled: CFTypeRef?, indexed: Bool) =
            switch (listed.contains(.attributedStringForRange) ? visible : nil, listed.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange])) {
                case (.some(let visible), _):
                    (
                        visible.location,
                        try AXValue.encode(visible).flatMap { (span: AXValue) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.attributedStringForRange, span) },
                        true,
                    )
                case (.none, true):
                    (
                        0,
                        try parameterized(.textMarkerRangeForUIElement, self).flatMap { (whole: CFTypeRef) throws(DomainError<AutomationReason>) -> CFTypeRef? in
                            try parameterized(.attributedStringForTextMarkerRange, whole)
                        },
                        false,
                    )
                case (.none, false):
                    (0, nil, true)
            }
        guard let styled = source.styled as? NSAttributedString, styled.length > 0 else { return [] }
        let start = source.start
        let ends: [Int] = source.indexed && listed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [start, start + max(styled.length - 1, 0)] : []
        let lines: [Int] = try ends.map { (index: Int) throws(DomainError<AutomationReason>) -> Int? in
            let raw: CFTypeRef? = try parameterized(.lineForIndex, index as NSNumber)
            return (raw as? NSNumber).map(\.intValue).flatMap { line in line == NSNotFound ? nil : line }
        }
        .compactMap(\.self)
        let following: [Int] = lines.count == 2 && lines[0] < lines[1] ? Array(stride(from: lines[0] + 1, through: lines[1], by: 1)) : []
        let breaks: [Int] = try following.map { (line: Int) throws(DomainError<AutomationReason>) -> Int? in
            let raw: CFTypeRef? = try parameterized(.rangeForLine, line as NSNumber)
            return raw.flatMap { value in
                AttributeValue(value, interning: intern)?.range.map { range in range.location - start }
            }
        }
        .compactMap(\.self)
        let rawRuns = sequence(state: 0) { index -> (range: NSRange, attributes: [NSAttributedString.Key: Any])? in
            guard index < styled.length else { return nil }
            var effective = NSRange()
            let attributes = unsafe styled.attributes(at: index, effectiveRange: &effective)
            index = NSMaxRange(effective)
            return (effective, attributes)
        }
        let collected = rawRuns.flatMap { run in
            let cuts = [run.range.location] + breaks.filter { cut in run.range.location < cut && cut < NSMaxRange(run.range) } + [NSMaxRange(run.range)]
            return zip(cuts, cuts.dropFirst()).map { startCut, endCut in
                (range: NSRange(location: startCut, length: endCut - startCut), attributes: run.attributes)
            }
        }
        return try collected.map { run throws(DomainError<AutomationReason>) in
            let bounds = CFRange(location: start + run.range.location, length: run.range.length)
            let frame: CFTypeRef? =
                try source.indexed && listed.contains(.boundsForRange)
                ? AXValue.encode(bounds).flatMap { (boxed: AXValue) throws(DomainError<AutomationReason>) -> CFTypeRef? in try parameterized(.boundsForRange, boxed) } : nil
            return Control.Run(
                range: Control.TextRange(location: bounds.location, length: bounds.length),
                text: styled.attributedSubstring(from: run.range).string,
                attributes: Dictionary(
                    uniqueKeysWithValues: run.attributes.compactMap { key, value in AttributeValue(value as CFTypeRef, interning: intern).map { decoded in (key.rawValue, decoded) } }
                ),
                frame: frame.flatMap { value in AttributeValue(value, interning: intern)?.rect }.flatMap { rect in rect.isEmpty ? nil : rect },
            )
        }
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(DomainError<AutomationReason>) -> Bool {
        let status = isSettable(attribute)
        return switch status.answer {
            case .success: status.settable
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func failure(_ error: AXError, reading attribute: String) -> DomainError<AutomationReason> {
        let subject: String = process.flatMap(ProcessInstance.name(of:)).map { application in "\(attribute) of \(application)" } ?? attribute
        return DomainError<AutomationReason>(error, subject: subject, process: process) {
            DomainError<AutomationReason>(subject: "\(attribute) of \(self.diagnosticName)", reason: .accessibility(AccessibilityStatus(error)))
        }
    }

    func answered<Value>(_ answer: AXError, _ value: Value?, reading attribute: String) throws(DomainError<AutomationReason>) -> Value? {
        switch answer {
            case .success: value
            case .cannotComplete, .apiDisabled: throw failure(answer, reading: attribute)
            default: nil
        }
    }
}
