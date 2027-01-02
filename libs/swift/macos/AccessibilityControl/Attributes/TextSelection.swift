internal import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Encoding
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension Element {
    public final class TextSelection: Sendable {
        public enum Replacement: Sendable {
            case plain(String)
            case attributed(AttributedText<Element>)

            fileprivate var value: AttributeValue<Element> {
                switch self {
                case .plain(let text): .text(value: text)
                case .attributed(let styled): .attributedText(value: styled)
                }
            }
        }

        public let element: Element
        public let text: String
        public let ranges: [Range<Int>]
        public let markers: TextMarkerRange?
        fileprivate let application: Element?
        private let submitted = Mutex(false)

        fileprivate init(element: Element, text: String, ranges: [Range<Int>], application: Element?, markers: TextMarkerRange?) {
            (self.element, self.text, self.ranges, self.application, self.markers) = (element, text, ranges, application, markers)
        }

        public func replace(with replacement: Replacement) async throws(AccessibilityError) -> Bool {
            @Sendable func write(_ selection: TextSelection) throws(AccessibilityError) -> Bool {
                let value = try selection.element.client.resolveHandles(in: replacement.value, relativeTo: selection.element)
                let target = selection.submitted.withLock { exchange(&$0, with: true) ? nil : selection.element }
                do throws(AccessibilityError) { try target?.rawValue.set(.selectedText, to: value) } catch where error != .unansweredMayHaveRun {
                    selection.submitted.withLock { $0 = false }
                    throw error
                }
                return target != nil
            }
            return switch application {
            case .some: try await element.client.systemWide.requesting(priority: element.priority ?? .high, timeout: element.messagingTimeout).focusedSelection(matching: self, write) ?? false
            case nil:
                try await element.access(call: .action) { [self] raw throws(AccessibilityError) in
                    try raw.unprotected(call: .action) { () throws(AccessibilityError) in try element.selection(in: nil, matching: self).map(write) ?? false } ?? false
                }
            }
        }

        fileprivate func matches(_ document: String) -> Bool {
            let units = document.utf16
            let parts = ranges.compactMap { range -> String? in
                let start = units.index(units.startIndex, offsetBy: range.lowerBound, limitedBy: units.endIndex)
                let end = start.flatMap { units.index($0, offsetBy: range.count, limitedBy: units.endIndex) }
                return start?.samePosition(in: document.unicodeScalars).flatMap { first in end?.samePosition(in: document.unicodeScalars).map { String(decoding: units[first..<$0], as: UTF16.self) } }
            }
            return parts.count == ranges.count && parts.joined().utf16.elementsEqual(text.utf16)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccessibilityClient {
    public func focusedSelection(priority: TaskPriority? = nil, timeout: Duration? = nil) async throws(AccessibilityError) -> Element.TextSelection {
        try await systemWide.requesting(priority: priority, timeout: timeout).focusedSelection { $0 }.required(or: .absent)
    }
}

extension Element {
    private func focus(matching expected: Element?) throws(AccessibilityError) -> (application: Element, field: Element?)? {
        let name = Element.names.focusedApplication.name
        let read = element.attributes([name, .focusedUIElement], required: [name])
        let application = try read.element(name).map { raw throws(AccessibilityError) in try bind(raw) }
        switch application {
        case let app? where app.process != nil && (expected == nil || expected == app):
            do throws(AccessibilityError) {
                let reported = try read.element(.focusedUIElement).map { raw throws(AccessibilityError) in try bind(raw) }
                return (app, reported == app ? nil : reported)
            } catch where error.isAbsent { return (app, nil) }
        case nil where read[name]?.observation == .refused(.attributeUnsupported): throw .init(.attributeUnsupported)
        default: return nil
        }
    }

    private func focusedField(in app: Element) throws(AccessibilityError) -> Element? {
        let read = app.rawValue.attributes([.focusedUIElement], required: [.focusedUIElement])
        let field = try read.element(.focusedUIElement).map { raw throws(AccessibilityError) in try bind(raw) }
        return switch try focus(matching: app) {
        case nil: nil
        case .some where read[.focusedUIElement]?.observation == .refused(.attributeUnsupported): throw .init(.attributeUnsupported)
        case let current? where current.field == nil || current.field == field: field
        default: nil
        }
    }

    fileprivate func focusedSelection<Value: Sendable>(
        matching original: TextSelection? = nil, _ operation: @escaping @Sendable (TextSelection) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value? {
        let start = client.currentInstant()
        let active = try await access(startingAt: start) { _ throws(AccessibilityError) in try focus(matching: original?.application) }
        let field: Element? =
            switch active {
            case (let app, nil)?: try await app.access(startingAt: start) { _ throws(AccessibilityError) in try focusedField(in: app) }
            default: active?.field
            }
        switch (active?.application, field) {
        case (let app?, let field?) where field != app && field.applicationProcess == app.applicationProcess && (original == nil || original?.element == field):
            let target = original?.element ?? field
            return try await target.access(call: original == nil ? .read : .action, startingAt: start) { raw throws(AccessibilityError) in
                let current = try raw.unprotected { () throws(AccessibilityError) -> TextSelection? in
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
    }

    public func isTextProtected() async throws(AccessibilityError) -> Bool { try await access { raw throws(AccessibilityError) in try raw.isTextProtected() } }

    public func textSelection() async throws(AccessibilityError) -> TextSelection {
        try await access { raw throws(AccessibilityError) in try raw.unprotected { () throws(AccessibilityError) in try selection(in: nil, matching: nil).required(or: .absent) }.required(or: .absent)
        }
    }

    fileprivate func selection(in application: Element?, matching original: TextSelection?) throws(AccessibilityError) -> TextSelection? {
        let read = rawValue.selectionAttributes()
        let ranges = try read.value(.selectedTextRanges)?.list.required().map { item throws(AccessibilityError) in try item.characterRange.required() } ?? []
        switch ranges.count {
        case 2...:
            let parts = try ranges.map { range throws(AccessibilityError) in
                let part = try rawValue.text(in: range).required(or: .absent)
                try AccessibilityError.require(part.utf16.count == range.count, .init(.notEnoughPrecision))
                return part
            }
            let current = TextSelection(element: self, text: parts.joined(), ranges: ranges, application: application, markers: nil)
            switch original {
            case nil: return current
            case let prior?:
                try AccessibilityError.require(rawValue.isSettable(.selectedText), .unsupported)
                let document = try rawValue.documentText(using: rawValue.fullTextMarkerRange).required(or: .absent)
                return ranges == prior.ranges && current.text.utf16.elementsEqual(prior.text.utf16) && prior.matches(document) ? prior : nil
            }
        default:
            let current = try selection(on: rawValue, preferringMarkers: original?.markers != nil, matching: original, reading: read)
            switch (current, original) {
            case (nil, _): return nil
            case (let (text?, range?, markers)?, nil):
                try AccessibilityError.require(text.utf16.count == range.count, .malformed)
                return TextSelection(element: self, text: text, ranges: [range], application: application, markers: markers)
            case (let (text?, range?, _)?, let prior?): return [range] == prior.ranges && prior.text.utf16.elementsEqual(text.utf16) ? prior : nil
            default: throw .absent
            }
        }
    }

    package func selection(
        on raw: AXUIElement, preferringMarkers: Bool = false, matching original: TextSelection? = nil, reading: AXUIElement.Attributes? = nil
    ) throws(AccessibilityError) -> (text: String?, range: Range<Int>?, markers: TextMarkerRange?)? {
        lazy var whole = Result(catching: raw.fullTextMarkerRange)
        let unchanged =
            try original.map { prior throws(AccessibilityError) in
                try AccessibilityError.require(raw.isSettable(.selectedText), .unsupported)
                let document = try raw.documentText { () throws(AccessibilityError) in try whole.get() }
                return try prior.matches(document.required(or: .absent))
            } ?? true
        let read = reading ?? raw.selectionAttributes(limit: 1)
        let ranges = try read.value(.selectedTextRanges)?.list.required()
        let listed = try ranges?.first?.characterRange.required()
        let indexed = try read.value(.selectedTextRange)?.characterRange.required() ?? listed
        let direct = try read.value(.selectedText)?.string.required()
        func selected(_ range: Range<Int>, markers: TextMarkerRange? = nil) throws(AccessibilityError) -> String? {
            switch (direct, markers) {
            case (let text?, _) where !text.isEmpty: text
            case _ where range.isEmpty: ""
            case (_, let markers?): try raw.text(in: markers.value)
            case (_, nil): try raw.text(in: range)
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

extension AXUIElement {
    fileprivate func selectionAttributes(limit: Int = .max) -> Attributes {
        let names: [NSAccessibility.Attribute] = [.selectedTextRanges, .selectedTextRange, .selectedText]
        return attributes(names, required: Set(names), decoding: .init(arrayLimit: limit))
    }
}
