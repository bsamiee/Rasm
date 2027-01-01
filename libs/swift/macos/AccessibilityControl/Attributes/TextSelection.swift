internal import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Encoding
internal import Processes

internal import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

extension Element {
    public struct TextSelection: Sendable {
        public let element: Element
        public let text: String
        public let range: Range<Int>
        fileprivate let application: Element
        fileprivate let markers: TextMarkerRange?
        fileprivate let submitted = OSAllocatedUnfairLock(initialState: false)

        public func replace(
            with text: String, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Bool {
            try await submitted.withLock { $0 }
                ? false
                : element.client.withFocusedSelection(matching: self, priority: priority, timeout: timeout, file: file, line: line) { current throws(AccessibilityError) in
                    let target = current.submitted.withLock { exchange(&$0, with: true) ? nil : current.element }
                    do throws(AccessibilityError) { try target?.rawValue.set(.selectedText, to: .text(value: text)) } catch where error.cause != .unansweredMayHaveRun {
                        current.submitted.withLock { $0 = false }
                        throw error
                    }
                    return target != nil
                } ?? false
        }

        fileprivate func matches(_ document: String) -> Bool {
            let units = document.utf16
            let start = units.index(units.startIndex, offsetBy: range.lowerBound, limitedBy: units.endIndex)
            let end = start.flatMap { units.index($0, offsetBy: range.count, limitedBy: units.endIndex) }
            return switch (start?.samePosition(in: document.unicodeScalars), end?.samePosition(in: document.unicodeScalars)) {
            case (let first?, let last?): units[first..<last].elementsEqual(text.utf16)
            default: false
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccessibilityClient {
    public func focusedSelection(priority: Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Element.TextSelection {
        try await withFocusedSelection(priority: priority, timeout: timeout, file: file, line: line) { $0 }.required(or: .absent.located(file: file, line: line))
    }

    private func focus(matching expected: Element?) throws(AccessibilityError) -> (application: Element, field: Element?)? {
        let name = Element.names.focusedApplication.name
        let read = ProcessRequests.system.attributes([name, .focusedUIElement], required: [name])
        switch try read.element(name).map(bind) {
        case let app? where app.process != nil && (expected == nil || expected == app):
            do throws(AccessibilityError) {
                let reported = try read.element(.focusedUIElement).map(bind)
                return (app, reported == app ? nil : reported)
            } catch where error.isAbsent { return (app, nil) }
        case nil where read[name]?.observation == .refused(.attributeUnsupported): throw .init(.attributeUnsupported)
        default: return nil
        }
    }

    private func focusedField(in app: Element) throws(AccessibilityError) -> Element? {
        let read = app.rawValue.attributes([.focusedUIElement], required: [.focusedUIElement])
        let field = try read.element(.focusedUIElement).map(bind)
        return switch try focus(matching: app) {
        case nil: nil
        case .some where read[.focusedUIElement]?.observation == .refused(.attributeUnsupported): throw .init(.attributeUnsupported)
        case let current? where current.field == nil || current.field == field: field
        default: nil
        }
    }

    fileprivate func withFocusedSelection<Value: Sendable>(
        matching original: Element.TextSelection? = nil, priority: Priority, timeout: Duration?, file: StaticString, line: UInt,
        _ operation: @escaping @Sendable (Element.TextSelection) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value? {
        let start = currentInstant()
        do throws(AccessibilityError) {
            let active = try await systemWide.access(priority: priority, timeout: timeout, startingAt: start) { [self] _ throws(AccessibilityError) in try focus(matching: original?.application) }
            let field: Element? =
                switch active {
                case (let app, nil)?: try await app.access(priority: priority, timeout: timeout, startingAt: start) { [self] _ throws(AccessibilityError) in try focusedField(in: app) }
                default: active?.field
                }
            switch (active?.application, field) {
            case (let app?, let field?) where field != app && field.applicationProcess == app.applicationProcess && (original == nil || original?.element == field):
                let target = original?.element ?? field
                return try await target.access(priority: priority, call: original == nil ? .read : .action, timeout: timeout, startingAt: start) { [self] raw throws(AccessibilityError) in
                    let current = try raw.unprotected { () throws(AccessibilityError) -> Element.TextSelection? in
                        try target.selection(in: app, matching: original).flatMap { selection throws(AccessibilityError) in
                            switch try focus(matching: app) {
                            case (let owner, nil)?: try focusedField(in: owner) == target ? selection : nil
                            case let active: active?.field == target ? selection : nil
                            }
                        }
                    }.required(or: .absent)
                    return try current.map(operation)
                }
            default: return nil
            }
        } catch { throw error.located(file: file, line: line) }
    }
}

extension Element {
    public func isTextProtected(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Bool {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.isTextProtected() }
    }

    fileprivate func selection(in application: Element, matching original: TextSelection?) throws(AccessibilityError) -> TextSelection? {
        let current = try selection(on: rawValue, preferringMarkers: original?.markers != nil, matching: original)
        switch (current, original) {
        case (nil, _): return nil
        case (let (text?, range?, markers)?, nil):
            try AccessibilityError.require(text.utf16.count == range.count, .malformed)
            return TextSelection(element: self, text: text, range: range, application: application, markers: markers)
        case (let (text?, range?, _)?, let prior?): return range == prior.range && prior.text.utf16.elementsEqual(text.utf16) ? prior : nil
        default: throw .absent
        }
    }

    package func selection(
        on raw: AXUIElement, preferringMarkers: Bool = false, matching original: TextSelection? = nil
    ) throws(AccessibilityError) -> (text: String?, range: Range<Int>?, markers: TextMarkerRange?)? {
        lazy var whole = Result(catching: raw.fullTextMarkerRange)
        let unchanged =
            try original.map { prior throws(AccessibilityError) in
                try AccessibilityError.require(raw.isSettable(.selectedText), .unsupported)
                let document = try raw.documentText { () throws(AccessibilityError) in try whole.get() }
                return try prior.matches(document.required(or: .absent))
            } ?? true
        let names: [NSAccessibility.Attribute] = [.selectedTextRanges, .selectedTextRange, .selectedText]
        let read = raw.attributes(names, required: Set(names), decoding: .init(arrayLimit: 1))
        let ranges = try read.value(.selectedTextRanges)?.list.required()
        let listed = try ranges?.first?.characterRange.required()
        let indexed = try read.value(.selectedTextRange)?.characterRange.required() ?? listed
        let direct = try read.value(.selectedText)?.string.required()
        func selected(_ range: Range<Int>, markers: TextMarkerRange? = nil) throws(AccessibilityError) -> String? {
            switch direct {
            case let text? where !text.isEmpty: text
            case _ where range.isEmpty: ""
            default: try markers == nil ? raw.text(in: range) : markers?.text(on: self)
            }
        }
        func marked() throws(AccessibilityError) -> (String?, Range<Int>?, TextMarkerRange?)? {
            switch try textMarkerRange(on: raw) {
            case nil: return (direct, nil, nil)
            case let markers?:
                let offsets = try markers.selectedOffsets(in: whole.get().required(or: .absent), matching: original?.markers)
                return switch offsets {
                case let range? where (indexed ?? range) == range && (ranges?.isEmpty != true || range.isEmpty): (try selected(range, markers: markers), range, markers)
                default: nil
                }
            }
        }
        return switch indexed {
        case _ where !unchanged || read[.selectedTextRanges]?.truncated == true: nil
        case let range? where (listed ?? range) != range || ranges?.isEmpty == true && !range.isEmpty: nil
        case let range? where !preferringMarkers:
            switch try selected(range) {
            case let text?: (text, range, nil)
            case nil: try marked()
            }
        case nil where original != nil && !preferringMarkers: throw .absent
        default: try marked()
        }
    }
}
