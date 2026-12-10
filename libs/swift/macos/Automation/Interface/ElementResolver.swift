import AppKit
@unsafe @preconcurrency import ApplicationServices.HIServices
import CasePathsCore
@unsafe @preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import KeyLayout
import Processes
import Synchronization
import System
import Trust
package import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

package typealias Element = AccessibilityElement

// --- [SERVICES] ------------------------------------------------------------------------

final class ElementObservation: Sendable {
    // --- [STATE]

    typealias Handler = @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void

    private final class State: Sendable {
        @unsafe static let deliver: AXObserverCallbackWithInfo = { _, element, notification, info, refcon in
            guard let observer = unsafe refcon else { return }
            let state = unsafe Unmanaged<State>.fromOpaque(observer).takeUnretainedValue()
            guard state.delivering.load(ordering: .acquiring) else { return }
            let rawInfo = info as? [String: Any] ?? [:]
            let details = Dictionary(uniqueKeysWithValues: rawInfo.map { key, value in (NSAccessibility.NotificationUserInfoKey(rawValue: key), value) })
            state.handler(element, NSAccessibility.Notification(rawValue: notification as String), details)
        }

        let observer: AXObserver
        let handler: Handler
        let delivering = Atomic<Bool>(true)
        private let runLoopSource: RunLoopSource

        init(process: pid_t, handler: @escaping Handler) throws(AutomationError) {
            var created: AXObserver?
            let answer: AXError = unsafe AXObserverCreateWithInfoCallback(process, Self.deliver, &created)
            guard answer == .success, let created else {
                throw AutomationError(answer, subject: "AXObserver(\(process))", process: process)
            }
            observer = created
            self.handler = handler
            runLoopSource = RunLoopSource(source: AXObserverGetRunLoopSource(created))
        }

        deinit {
            delivering.store(false, ordering: .releasing)
        }
    }

    private let state: State

    // --- [INITIALIZATION]

    init(process: pid_t, handler: @escaping Handler) throws(AutomationError) {
        state = try State(process: process, handler: handler)
    }

    deinit {
        state.delivering.store(false, ordering: .releasing)
    }

    // --- [OPERATIONS]

    func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        unsafe AXObserverAddNotification(state.observer, element, notification.rawValue as CFString, Unmanaged.passUnretained(state).toOpaque())
    }

    func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        AXObserverRemoveNotification(state.observer, element, notification.rawValue as CFString)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    private static let maxAncestorDepth = 256

    static func application(for process: pid_t) -> AXUIElement {
        AXUIElementCreateApplication(process)
    }

    var isRemoteWebContent: Bool {
        actualProcess != process
    }

    var ancestorChain: UnfoldSequence<Result<AXUIElement, AutomationError>, (next: Result<AXUIElement, AutomationError>?, seen: Set<AXUIElement>, depth: Int)> {
        sequence(state: (next: Optional(Result<AXUIElement, AutomationError>.success(self)), seen: Set([self]), depth: 0)) { state in
            guard let step = state.next else { return nil }
            switch step {
                case .success(let current) where state.depth < Self.maxAncestorDepth:
                    let parentRead = Result { () throws(AutomationError) -> AXUIElement? in try current.parentElement() }
                    switch parentRead {
                        case .success(let nextParent?) where state.seen.insert(nextParent).inserted:
                            state.depth += 1
                            state.next = .success(nextParent)
                        case .success:
                            state.next = nil
                        case .failure(let error):
                            state.next = .failure(error)
                    }
                case .success, .failure:
                    state.next = nil
            }
            return step
        }
    }

    func parentElement() throws(AutomationError) -> AXUIElement? {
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

    func element() throws(AutomationError) -> (element: AccessibilityElement, handles: [AXUIElement]) {
        let handles = Mutex<[AXUIElement]>([self])
        let read = element(0) { handle in
            handles.withLock { held in
                held.append(handle)
                return held.count - 1
            }
        }
        let built = try answered(read.answer, read.element, reading: "element") ?? read.element
        return (built, handles.withLock { held in held })
    }

    func readElement(_ id: Int, interning intern: (AXUIElement) -> Int) throws(AutomationError) -> AccessibilityElement {
        let read = element(id, interning: intern)
        return try answered(read.answer, read.element, reading: "element") ?? read.element
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> AttributeValue? {
        let result = rawAttribute(attribute)
        let payload = try answered(result.answer, result.value, reading: attribute.rawValue)
        return payload.flatMap { raw in AttributeValue(raw) { _ in nil } }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> [AXUIElement] {
        let result = rawAttribute(attribute)
        guard let payload = try answered(result.answer, result.value, reading: attribute.rawValue),
            let items = payload as? [AnyObject]
        else { return [] }
        return items.compactMap(Self.decode)
    }

    func elements(_ attribute: NSAccessibility.Attribute, in window: Range<Int>) throws(AutomationError) -> [AXUIElement] {
        var total: CFIndex = 0
        let counted: AXError = unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &total)
        let validated = try answered(counted, total, reading: attribute.rawValue)
        guard let validated, window.lowerBound < validated else { return [] }
        var listed: CFArray?
        let answer: AXError = unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, window.lowerBound, window.count, &listed)
        let payload = try answered(answer, listed, reading: attribute.rawValue)
        return ((payload as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(AutomationError) -> CFTypeRef? {
        let result = (self as AXUIElement).parameterized(attribute, parameter) as (answer: AXError, value: CFTypeRef?)
        return try answered(result.answer, result.value, reading: attribute.rawValue)
    }

    func readParameterizedAttributes() throws(AutomationError) -> Set<NSAccessibility.ParameterizedAttribute> {
        let result = parameterizedAttributes()
        return try answered(result.answer, result.attributes, reading: "parameterized attributes") ?? []
    }

    func elements(matching keys: [NSAccessibilitySearchKey], containing text: String?, visibleOnly: Bool) throws(AutomationError) -> [AXUIElement] {
        let stated: [String: Any] = [
            NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue),
            NSAccessibilitySearchResultsLimitKey: UInt32.max,
            kAXVisibleOnlyKey: visibleOnly,
        ]
        let predicate: [String: Any] = stated.merging(text.map { text in [NSAccessibilitySearchTextKey: text] } ?? [:]) { first, _ in first }
        let found: CFTypeRef? = try parameterized(.uiElementsForSearchPredicateParameterizedAttribute, predicate as CFDictionary)
        return ((found as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func runs(of read: AccessibilityElement, interning intern: (AXUIElement) -> Int) throws(AutomationError) -> [Control.Run] {
        let listed = try readParameterizedAttributes()
        let visible: CFRange? = read.values[.visibleCharacterRange]?.range.flatMap { range in
            range.length > 0 ? CFRange(location: range.location, length: range.length) : nil
        }
        let source: (start: Int, styled: CFTypeRef?, indexed: Bool) =
            switch (listed.contains(.attributedStringForRange) ? visible : nil, listed.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange])) {
                case (.some(let visible), _):
                    (
                        visible.location,
                        try AXValue.encode(visible).flatMap { (span: AXValue) throws(AutomationError) -> CFTypeRef? in try parameterized(.attributedStringForRange, span) },
                        true,
                    )
                case (.none, true):
                    (
                        0,
                        try parameterized(.textMarkerRangeForUIElement, self).flatMap { (whole: CFTypeRef) throws(AutomationError) -> CFTypeRef? in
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
        let lines: [Int] = try ends.map { (index: Int) throws(AutomationError) -> Int? in
            let raw: CFTypeRef? = try parameterized(.lineForIndex, index as NSNumber)
            return (raw as? NSNumber).map(\.intValue).flatMap { line in line == NSNotFound ? nil : line }
        }
        .compactMap(\.self)
        let following: [Int] = lines.count == 2 && lines[0] < lines[1] ? Array(stride(from: lines[0] + 1, through: lines[1], by: 1)) : []
        let breaks: [Int] = try following.map { (line: Int) throws(AutomationError) -> Int? in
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
        return try collected.map { run throws(AutomationError) in
            let bounds = CFRange(location: start + run.range.location, length: run.range.length)
            let frame: CFTypeRef? =
                try source.indexed && listed.contains(.boundsForRange)
                ? AXValue.encode(bounds).flatMap { (boxed: AXValue) throws(AutomationError) -> CFTypeRef? in try parameterized(.boundsForRange, boxed) } : nil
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

    func settable(_ attribute: NSAccessibility.Attribute) throws(AutomationError) -> Bool {
        let status = isSettable(attribute)
        return switch status.answer {
            case .success: status.settable
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func failure(_ error: AXError, reading attribute: String) -> AutomationError {
        let subject: String = process.flatMap(ProcessInstance.name(of:)).map { application in "\(attribute) of \(application)" } ?? attribute
        return AutomationError(error, subject: subject, process: process) {
            AutomationError(subject: "\(attribute) of \(self.diagnosticName)", reason: .accessibility(AccessibilityStatus(error)))
        }
    }

    func answered<Value>(_ answer: AXError, _ value: Value?, reading attribute: String) throws(AutomationError) -> Value? {
        switch answer {
            case .success: value
            case .cannotComplete, .apiDisabled: throw failure(answer, reading: attribute)
            default: nil
        }
    }
}
