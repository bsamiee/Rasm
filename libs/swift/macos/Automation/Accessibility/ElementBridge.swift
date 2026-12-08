import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePathsCore
import Concurrency
import Encoding
import Foundation
import Processes
import SPI.HIServices
import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

final class AXNotificationObserver: Sendable {
    typealias Handler = @Sendable (AXUIElement, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void

    private final class State: Sendable {
        static let deliver: AXObserverCallbackWithInfo = { _, element, notification, info, refcon in
            guard let refcon = unsafe refcon, case let state = unsafe Unmanaged<State>.fromOpaque(refcon).takeUnretainedValue(), state.delivering.load(ordering: .acquiring) else { return }
            state.handler(element, NSAccessibility.Notification(rawValue: notification as String), (info as? [NSAccessibility.NotificationUserInfoKey: Any]) ?? [:])
        }

        let observer: AXObserver
        let handler: Handler
        let delivering: Atomic<Bool> = Atomic(true)
        private let runLoopSource: RunLoopSource

        init(process: pid_t, handler: @escaping Handler) throws(ApplicationFailure) {
            var created: AXObserver?
            let answer: AXError = unsafe AXObserverCreateWithInfoCallback(process, Self.deliver, &created)
            guard answer == .success, let created else {
                throw ApplicationFailure(answer, subject: "AX notifications of \(ProcessInstance.name(of: process) ?? String(process))", process: process)
            }
            observer = created
            self.handler = handler
            runLoopSource = RunLoopSource(source: AXObserverGetRunLoopSource(created))
        }
    }

    private let state: State

    init(process: pid_t, handler: @escaping Handler) throws(ApplicationFailure) {
        state = try State(process: process, handler: handler)
    }

    deinit {
        state.delivering.store(false, ordering: .releasing)
        let retained = state
        DispatchQueue.main.async { _ = retained }
    }

    func addNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        unsafe AXObserverAddNotification(state.observer, element, notification.rawValue as CFString, Unmanaged.passUnretained(state).toOpaque())
    }

    func removeNotification(_ notification: NSAccessibility.Notification, for element: AXUIElement) -> AXError {
        AXObserverRemoveNotification(state.observer, element, notification.rawValue as CFString)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    // --- [IDENTITY]

    private static let maxAncestorDepth: Int = 256

    var process: pid_t? {
        var pid: pid_t = 0
        return unsafe AXUIElementGetPid(self, &pid) == .success ? pid : nil
    }

    var actualProcess: pid_t? {
        var pid: pid_t = 0
        return unsafe _AXUIElementGetActualPid(self, &pid) == .success ? pid : nil
    }

    var isRemoteWebContent: Bool {
        get throws(ApplicationFailure) { try actualProcess == process ? false : parameterizedAttributes().contains(.textMarkerRangeForUIElement) }
    }

    var drawingWindow: CGWindowID? {
        get throws(ApplicationFailure) {
            var window: CGWindowID = kCGNullWindowID
            let answer: AXError = unsafe _AXUIElementGetWindow(self, &window)
            return try answered(answer, window == kCGNullWindowID ? nil : window, reading: NSAccessibility.Attribute.window.rawValue)
        }
    }

    var window: CGWindowID? {
        get throws(ApplicationFailure) { try drawingWindow.map(resolveWindow(drawing:)) }
    }

    private func resolveWindow(drawing number: CGWindowID) throws(ApplicationFailure) -> CGWindowID {
        guard let process, let answering = actualProcess else { return number }
        let served: pid_t? = answering == process ? try responsibleProcess(of: process) : process
        guard let served, served != answering else { return number }
        let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionAll)
        guard let drawing = rows.first(where: { row in row.number == number }), drawing.owner == answering, let title = drawing.title else { return number }
        let twins = rows.lazy.filter { row in (row.owner == answering || row.owner == served) && row.frame == drawing.frame && row.title == title }
        let candidates: [pid_t: Set<CGWindowID>] = Dictionary(grouping: twins, by: \.owner).mapValues { matches in Set(matches.map(\.number)) }
        guard candidates[answering] == [number], let hosted = candidates[served], hosted.count == 1, let match = hosted.first, match != number else { return number }
        let owners: [CGWindowID: pid_t] = [number: answering, match: served]
        let consistent: Bool = rows.allSatisfy { row in
            guard let owner = owners[row.number] else { return true }
            return row.owner == owner && row.frame == drawing.frame && row.title == title
        }
        return consistent ? match : number
    }

    // --- [READS]

    func rawAttribute(_ attribute: NSAccessibility.Attribute) -> (answer: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let answer: AXError = unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value)
        return (answer, value)
    }

    func attributes(
        _ requested: [NSAccessibility.Attribute],
        interning intern: (AXUIElement) -> Int? = { _ in nil },
    ) -> (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) {
        var slots: CFArray?
        let error = unsafe AXUIElementCopyMultipleAttributeValues(self, requested.map(\.rawValue) as CFArray, [], &slots)
        guard error == .success else { return (error, [:]) }
        let entries: [(NSAccessibility.Attribute, AttributeValue)] = zip(requested, (slots as? [AnyObject]) ?? []).compactMap {
            (attribute: NSAccessibility.Attribute, slot: AnyObject) -> (NSAccessibility.Attribute, AttributeValue)? in
            let value: AttributeValue? = AttributeValue(slot, interning: intern)
            return value.map { (value: AttributeValue) -> (NSAccessibility.Attribute, AttributeValue) in (attribute, value) }
        }
        return (error, Dictionary(entries) { first, _ in first })
    }

    func actions() -> (answer: AXError, actions: [NSAccessibility.Action]) {
        var names: CFArray?
        let error = unsafe AXUIElementCopyActionNames(self, &names)
        return (error, ((names as? [String]) ?? []).map(NSAccessibility.Action.init(rawValue:)))
    }

    var role: NSAccessibility.Role? {
        get throws(ApplicationFailure) {
            try (attributePayload(.role) as? String).map(NSAccessibility.Role.init(rawValue:))
        }
    }

    var frame: CGRect? {
        get throws(ApplicationFailure) {
            let requested: [NSAccessibility.Attribute] = [.position, .size]
            let (answer, values) = attributes(requested)
            switch answer {
                case .success: break
                case .noValue, .attributeUnsupported: return nil
                case let error: throw failure(error, reading: "frame")
            }
            for attribute in requested {
                switch values[attribute] {
                    case .refused(.known(let error)): throw failure(error, reading: attribute.rawValue)
                    case .refused(.unknown(let code)):
                        throw ApplicationFailure(subject: attribute.rawValue, cause: NSError(domain: NSOSStatusErrorDomain, code: Int(code)))
                    default: break
                }
            }
            return values.frame
        }
    }

    var parent: AXUIElement? {
        get throws(ApplicationFailure) { try attributePayload(.parent).flatMap(Self.decode) }
    }

    var ancestors: UnfoldSequence<Result<AXUIElement, ApplicationFailure>, (next: Result<AXUIElement, ApplicationFailure>?, seen: Set<AXUIElement>, depth: Int)> {
        sequence(state: (next: Result<AXUIElement, ApplicationFailure>?.some(.success(self)), seen: Set<AXUIElement>([self]), depth: 0)) { state in
            guard let link = state.next else { return nil }
            guard case .success(let current) = link, state.depth < Self.maxAncestorDepth else {
                state.next = nil
                return link
            }
            state.depth += 1
            switch Result(catching: { () throws(ApplicationFailure) -> AXUIElement? in try current.parent }) {
                case .success(let parent?) where state.seen.insert(parent).inserted:
                    state.next = .success(parent)
                case .success:
                    state.next = nil
                case .failure(let failure):
                    state.next = .failure(failure)
            }
            return link
        }
    }

    func element(_ id: Int, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> (answer: AXError, element: Element) {
        var listing: CFArray?
        let listed: AXError = unsafe AXUIElementCopyAttributeNames(self, &listing)
        let names: [NSAccessibility.Attribute] = ((listing as? [String]) ?? []).map(NSAccessibility.Attribute.init(rawValue:))
        let sized: [NSAccessibility.Attribute] = names.contains(.ariaPosInSet) && !names.contains(.ariaSetSize) ? [.ariaSetSize] : []
        let read: (answer: AXError, values: [NSAccessibility.Attribute: AttributeValue]) =
            listed == .success ? attributes(names.filter { name in name != .rows } + sized, interning: intern) : (listed, [:])
        let offered: (answer: AXError, actions: [NSAccessibility.Action])? = read.answer == .success ? actions() : nil
        let performable: (answer: AXError, actions: [NSAccessibility.Action]) =
            switch offered {
                case .some((.success, let actions)): (.success, actions)
                case .some((.failure, _)), .some((.attributeUnsupported, _)), .some((.actionUnsupported, _)), .some((.notImplemented, _)): (.success, [])
                case .some((let unanswered, _)): (unanswered, [])
                case .none: (read.answer, [])
            }
        let described: (answer: AXError, descriptions: [NSAccessibility.Action: String]) = performable.actions.reduce(into: (answer: performable.answer, descriptions: [:])) { described, action in
            guard described.answer == .success, action.description == nil else { return }
            var text: CFString?
            let answer: AXError = unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &text)
            if answer == .success, let text, described.descriptions[action] == nil { described.descriptions[action] = text as String }
            if answer == .cannotComplete { described.answer = answer }
        }
        let role: NSAccessibility.Role? = described.answer == .success ? read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)) : nil
        var writable: DarwinBoolean = false
        let settableRead: AXError? =
            switch (role, read.values[.editableAncestor]) {
                case (.some(.textField), _), (.some(.textArea), _), (.some, .some(.element)):
                    unsafe AXUIElementIsAttributeSettable(self, NSAccessibility.Attribute.value.rawValue as CFString, &writable)
                case (.some, _), (.none, _): nil
            }
        var count: CFIndex = 0
        let rowsRead: AXError? =
            unsafe described.answer == .success && names.contains(.rows) ? AXUIElementGetAttributeValueCount(self, NSAccessibility.Attribute.rows.rawValue as CFString, &count) : nil
        var drawing: CGWindowID = kCGNullWindowID
        let windowRead: AXError? =
            switch role {
                case .some(.window), .some(.sheet), .some(.drawer), .some(.popover): unsafe _AXUIElementGetWindow(self, &drawing)
                case .some, .none: nil
            }
        let element = Element(
            id: id,
            values: read.values,
            actions: performable.actions,
            window: try windowRead == .success && drawing != kCGNullWindowID ? resolveWindow(drawing: drawing) : nil,
            descriptions: described.descriptions,
            settable: settableRead == .success ? writable.boolValue : nil,
            rows: rowsRead == .success ? count : nil,
        )
        return ([settableRead, rowsRead, windowRead].contains(.cannotComplete) ? .cannotComplete : described.answer, element)
    }

    func element() throws(ApplicationFailure) -> (element: Element, handles: [AXUIElement]) {
        var handles: [AXUIElement] = [self]
        let (answer, read) = try element(0) { handle in
            handles.append(handle)
            return handles.count - 1
        }
        guard answer == .success else { throw failure(answer, reading: "attributes") }
        return (read, handles)
    }

    func value(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> AttributeValue? {
        try attributePayload(attribute).flatMap { value in AttributeValue(value) { _ in nil } }
    }

    func elements(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> [AXUIElement] {
        guard let payload = try attributePayload(attribute) else { return [] }
        return ((payload as? [AnyObject]) ?? [payload]).compactMap(Self.decode)
    }

    private func attributePayload(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> CFTypeRef? {
        let result = rawAttribute(attribute)
        return switch result.answer {
            case .success: result.value
            case .noValue, .attributeUnsupported: nil
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func elements(_ attribute: NSAccessibility.Attribute, in window: Range<Int>) throws(ApplicationFailure) -> [AXUIElement] {
        var total: CFIndex = 0
        let counted: AXError = unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &total)
        guard counted == .success else { throw failure(counted, reading: attribute.rawValue) }
        var listed: CFArray?
        let answer: AXError = unsafe window.lowerBound < total ? AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, window.lowerBound, window.count, &listed) : .success
        guard answer == .success else { throw failure(answer, reading: attribute.rawValue) }
        return ((listed as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func parameterized(_ attribute: NSAccessibility.ParameterizedAttribute, _ parameter: CFTypeRef) throws(ApplicationFailure) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value)
        return switch error {
            case .success, .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported: value
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    func parameterizedAttributes() throws(ApplicationFailure) -> Set<NSAccessibility.ParameterizedAttribute> {
        var names: CFArray?
        let error: AXError = unsafe AXUIElementCopyParameterizedAttributeNames(self, &names)
        guard [.success, .noValue, .attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented].contains(error) else {
            throw failure(error, reading: "parameterized attributes")
        }
        return Set(((names as? [String]) ?? []).map(NSAccessibility.ParameterizedAttribute.init(rawValue:)))
    }

    func elements(matching keys: [NSAccessibilitySearchKey], containing text: String?, visibleOnly: Bool) throws(ApplicationFailure) -> [AXUIElement] {
        let stated: [String: Any] = [NSAccessibilitySearchIdentifiersKey: keys.map(\.rawValue), NSAccessibilitySearchResultsLimitKey: UInt32.max, kAXVisibleOnlyKey: visibleOnly]
        let predicate: [String: Any] = stated.merging(text.map { text in [NSAccessibilitySearchTextKey: text] } ?? [:]) { first, _ in first }
        let found: CFTypeRef? = try parameterized(.uiElementsForSearchPredicateParameterizedAttribute, predicate as CFDictionary)
        return ((found as? [AnyObject]) ?? []).compactMap(Self.decode)
    }

    func runs(of read: Element, interning intern: (AXUIElement) -> Int) throws(ApplicationFailure) -> [Control.Run] {
        let listed: Set<NSAccessibility.ParameterizedAttribute> = try parameterizedAttributes()
        let visible: CFRange? = read.values[.visibleCharacterRange]?.range.flatMap { (range: (location: Int, length: Int)) -> CFRange? in
            range.length > 0 ? CFRange(location: range.location, length: range.length) : nil
        }
        let source: (start: Int, styled: CFTypeRef?, indexed: Bool) =
            switch (listed.contains(.attributedStringForRange) ? visible : nil, listed.isSuperset(of: [.textMarkerRangeForUIElement, .attributedStringForTextMarkerRange])) {
                case (.some(let visible), _):
                    (
                        visible.location,
                        try AXValue.encode(visible).flatMap { (span: AXValue) throws(ApplicationFailure) -> CFTypeRef? in try parameterized(.attributedStringForRange, span) },
                        true,
                    )
                case (.none, true):
                    (
                        0,
                        try parameterized(.textMarkerRangeForUIElement, self).flatMap { (whole: CFTypeRef) throws(ApplicationFailure) -> CFTypeRef? in
                            try parameterized(.attributedStringForTextMarkerRange, whole)
                        },
                        false,
                    )
                case (.none, false): (0, nil, true)
            }
        guard let styled = source.styled as? NSAttributedString else { return [] }
        let start: Int = source.start
        let ends: [Int] = source.indexed && listed.isSuperset(of: [.lineForIndex, .rangeForLine]) ? [start, start + max(styled.length - 1, 0)] : []
        let lines: [Int] = try ends.map { (index: Int) throws(ApplicationFailure) -> Int? in
            (try parameterized(.lineForIndex, index as NSNumber) as? NSNumber).map(\.intValue).flatMap { (line: Int) -> Int? in line == NSNotFound ? nil : line }
        }.compactMap(\.self)
        let following: [Int] = lines.count == 2 ? Array(stride(from: lines[0] + 1, through: lines[1], by: 1)) : []
        let breaks: [Int] = try following.map { (line: Int) throws(ApplicationFailure) -> Int? in
            try parameterized(.rangeForLine, line as NSNumber).flatMap { (value: CFTypeRef) -> Int? in
                AttributeValue(value, interning: intern)?.range.map { (range: (location: Int, length: Int)) -> Int in range.location - start }
            }
        }.compactMap(\.self)
        var collected: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        unsafe styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
            let cuts: [Int] = [range.location] + breaks.filter { (cut: Int) -> Bool in range.location < cut && cut < NSMaxRange(range) } + [NSMaxRange(range)]
            collected += zip(cuts, cuts.dropFirst()).map { (pair: (Int, Int)) -> (range: NSRange, attributes: [NSAttributedString.Key: Any]) in
                (NSRange(location: pair.0, length: pair.1 - pair.0), attributes)
            }
        }
        return try collected.map { run throws(ApplicationFailure) in
            let bounds = CFRange(location: start + run.range.location, length: run.range.length)
            let frame: CFTypeRef? =
                try source.indexed && listed.contains(.boundsForRange)
                ? AXValue.encode(bounds).flatMap { (boxed: AXValue) throws(ApplicationFailure) -> CFTypeRef? in try parameterized(.boundsForRange, boxed) } : nil
            return Control.Run(
                range: Control.TextRange(location: bounds.location, length: bounds.length),
                text: styled.attributedSubstring(from: run.range).string,
                attributes: Dictionary(
                    uniqueKeysWithValues: run.attributes.compactMap { key, value in AttributeValue(value as CFTypeRef, interning: intern).map { value in (key.rawValue, value) } }
                ),
                frame: frame.flatMap { value in AttributeValue(value, interning: intern)?.rect }.flatMap { (rect: CGRect) -> CGRect? in rect.isEmpty ? nil : rect },
            )
        }
    }

    func settable(_ attribute: NSAccessibility.Attribute) throws(ApplicationFailure) -> Bool {
        var settable: DarwinBoolean = false
        let error = unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable)
        return switch error {
            case .success: settable.boolValue
            case .noValue, .attributeUnsupported: false
            case let error: throw failure(error, reading: attribute.rawValue)
        }
    }

    var name: String {
        let values = attributes([.roleDescription, .role, .title, .description, .attributedDescription]).values
        let role: String = values[.roleDescription]?.text.flatMap { text in text.isEmpty ? nil : text } ?? values[.role]?.text ?? NSAccessibility.Role.unknown.rawValue
        let label: String? = [values[.title], values[.description], values[.attributedDescription]].lazy.compactMap { value in value?.text }.first { text in !text.isEmpty }
        return label.map { label in "\(role) \(String(reflecting: label))" } ?? role
    }

    func failure(_ error: AXError, reading attribute: String) -> ApplicationFailure {
        let subject: String = process.flatMap(ProcessInstance.name(of:)).map { application in "\(attribute) of \(application)" } ?? attribute
        return ApplicationFailure(error, subject: subject, process: process) {
            ApplicationFailure(subject: "\(attribute) of \(self.name)", reason: .accessibility(error))
        }
    }

    func answered<Value>(_ answer: AXError, _ value: Value?, reading attribute: String) throws(ApplicationFailure) -> Value? {
        switch answer {
            case .success: value
            case .cannotComplete, .apiDisabled: throw failure(answer, reading: attribute)
            default: nil
        }
    }
}
