public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

protocol AXValueContent { static var valueType: AXValueType { get } }

protocol CoreFoundationType: AnyObject { static var typeID: CFTypeID { get } }

extension CoreFoundationType { static func decode(_ value: CFTypeRef) -> Self? { CFGetTypeID(value) == typeID ? unsafe unsafeDowncast(value, to: Self.self) : nil } }

@MemberwiseInit(.package) package struct AXElementHandle: Hashable, Sendable { @Init(label: "_") package let element: AXUIElement }

// --- [OPERATIONS] ----------------------------------------------------------------------

func written<Value, Status, Failure: Error>(_ value: consuming Value, by call: (inout Value) throws(Failure) -> Status) throws(Failure) -> (Status, Value) {
    let status = try call(&value)
    return (status, consume value)
}

extension AXTextMarker: CoreFoundationType { static var typeID: CFTypeID { AXTextMarkerGetTypeID() } }
extension AXTextMarkerRange: CoreFoundationType { static var typeID: CFTypeID { AXTextMarkerRangeGetTypeID() } }
extension AXUIElement: CoreFoundationType { static var typeID: CFTypeID { AXUIElementGetTypeID() } }
extension AXValue: CoreFoundationType { static var typeID: CFTypeID { AXValueGetTypeID() } }
extension CFAttributedString: CoreFoundationType { static var typeID: CFTypeID { CFAttributedStringGetTypeID() } }
extension CFArray: CoreFoundationType { static var typeID: CFTypeID { CFArrayGetTypeID() } }

extension AXError: AXValueContent { static var valueType: AXValueType { .axError } }
extension CFRange: AXValueContent { static var valueType: AXValueType { .cfRange } }
extension CGPoint: AXValueContent { static var valueType: AXValueType { .cgPoint } }
extension CGRect: AXValueContent { static var valueType: AXValueType { .cgRect } }
extension CGSize: AXValueContent { static var valueType: AXValueType { .cgSize } }

extension AXValue {
    static func encode<Content: AXValueContent & BitwiseCopyable>(_ content: Content) -> AXValue? { withUnsafePointer(to: content) { structure in unsafe AXValueCreate(Content.valueType, structure) } }

    func decode<Content: AXValueContent & BitwiseCopyable>(_ zero: Content, accepting valid: (Content) -> Bool = { _ in true }) -> Content? {
        let (isDecoded, content) = written(zero) { content in unsafe AXValueGetValue(self, Content.valueType, &content) }
        return isDecoded && valid(content) ? content : nil
    }
}

extension AXUIElement {
    func readOutcome<Value>(
        _ initial: consuming Value, call: AccessibilityCall = .read, until deadline: ContinuousClock.Instant? = nil, by operation: (inout Value) throws(AccessibilityError) -> AXError
    ) throws(AccessibilityError) -> (AXError, Value) {
        try written(consume initial) { value throws(AccessibilityError) in try ProcessRequests.send(self, call: call, until: deadline) { () throws(AccessibilityError) in try operation(&value) } }
    }

    private func copyNames<Name: RawRepresentable<String>>(by copy: (inout CFArray?) -> AXError) throws(AccessibilityError) -> [Name] {
        let (answer, list) = try readOutcome(nil, by: copy)
        try answer.check()
        return try list.required(or: .missing).objects.map { item throws(AccessibilityError) in try (item as? String).flatMap(Name.init(rawValue:)).required() }
    }

    private func copyValue(call: AccessibilityCall = .read, by copy: (inout CFTypeRef?) -> AXError) throws(AccessibilityError) -> (AXError, CFTypeRef?) {
        try readOutcome(CFTypeRef?.none, call: call) { value throws(AccessibilityError) in
            let answer = copy(&value)
            switch (answer, value.flatMap(AXValue.decode)) {
            case (.success, let error?) where AXValueGetType(error) == .axError:
                value = nil
                return try error.decode(AXError.success) { $0 != .success }.required()
            default: return answer
            }
        }
    }

    // --- [IDENTITY]

    package var process: pid_t? { Self.reportedProcess(written(pid_t.zero) { pid in unsafe AXUIElementGetPid(self, &pid) }) }
    package var actualProcess: pid_t? { Self.reportedProcess(written(pid_t.zero) { pid in unsafe getActualPid(&pid) }) }

    package func drawingWindow(until deadline: ContinuousClock.Instant? = nil) throws(AccessibilityError) -> CGWindowID? {
        let (answer, window) = try readOutcome(kCGNullWindowID, until: deadline) { window in unsafe getWindow(&window) }
        try answer.check()
        return window == kCGNullWindowID ? nil : window
    }

    private static func reportedProcess(_ read: (status: AXError, pid: pid_t)) -> pid_t? { read.status == .success && read.pid > 0 ? read.pid : nil }

    // --- [ATTRIBUTES]

    package var role: NSAccessibility.Role? {
        get throws(AccessibilityError) { try value(.role).map { value throws(AccessibilityError) in try NSAccessibility.Role(rawValue: value.text.required()) } }
    }

    package var frame: CGRect? {
        get throws(AccessibilityError) {
            let read = attributes([.position, .size, .frame])
            let origin = try read.value(.position)?.point.required()
            let size = try read.value(.size)?.size.required()
            return switch (origin, size) {
            case (let origin?, let size?): CGRect(origin: origin, size: size)
            default: try read.value(.frame)?.rect.required()
            }
        }
    }

    package func observation(of attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeObservation<AXElementHandle> { try observeField(attribute, decoding: .init()).observation }
    package func value(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle>? { try observation(of: attribute).value() }

    func observeField(_ attribute: NSAccessibility.Attribute, decoding: AttributeDecoding) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
        do throws(AccessibilityError) {
            let (status, value) = try readAttribute(attribute)
            return .init(attribute, answer: status, raw: value, decoding: decoding)
        } catch where error == .malformed { return .init(name: attribute, observation: .malformed) }
    }

    func rawAttribute(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> CFTypeRef? {
        let (status, value) = try readAttribute(attribute)
        return try status.answered(value)
    }

    private func readAttribute(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> (AXError, CFTypeRef?) {
        try copyValue { value in unsafe AXUIElementCopyAttributeValue(self, attribute.rawValue as CFString, &value) }
    }

    // --- [COLLECTIONS]

    package func element(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AXUIElement? {
        try value(attribute).map { value throws(AccessibilityError) in try value.reference.get().element }
    }

    package func elements(_ attribute: NSAccessibility.Attribute, in range: Range<Int>? = nil, limit: Int? = nil) throws(AccessibilityError) -> (elements: [AXUIElement], truncated: Bool) {
        switch (range, limit) {
        case (nil, let limit?):
            let page = try elementSlots(attribute, limit: limit)
            return (try page.slots.map { slot throws(AccessibilityError) in try slot.get().element }, page.truncated)
        case (let range?, let maximum):
            let field = try page(attribute, in: range)
            let items = try field.observation.offeredValue()?.requiredElements() ?? []
            let count = max(0, maximum ?? items.count)
            return (Array(items.prefix(count)), field.truncated || count < items.count)
        case (nil, nil): return (try value(attribute)?.requiredElements(allowingSingle: !Self.isCollection(attribute)) ?? [], false)
        }
    }

    func elementSlots(_ attribute: NSAccessibility.Attribute, limit: Int) throws(AccessibilityError) -> (slots: [Result<AXElementHandle, AccessibilityError>], truncated: Bool) {
        switch limit {
        case ...0: return ([], (try count(of: attribute) ?? 0) > 0)
        default:
            let field = try page(attribute, in: 0..<(min(limit, Int.max - 1) + 1))
            let items = try field.observation.offeredValue()?.list ?? []
            return (items.prefix(limit).map(\.reference), field.truncated || items.count > limit || (field.count ?? 0) > items.count)
        }
    }

    package func windows() throws(AccessibilityError) -> ElementSnapshot<AXElementHandle> { try snapshot(requesting: .init(attributes: [.windows, .focusedWindow, .mainWindow])).element }

    package func count(of attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Int? {
        do throws(AccessibilityError) { return try attributeCount(attribute) } catch where error.isAbsent { return nil }
    }

    func attributeCount(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Int {
        let (answer, count) = try readOutcome(0) { count in unsafe AXUIElementGetAttributeValueCount(self, attribute.rawValue as CFString, &count) }
        try answer.check()
        try AccessibilityError.require((0..<NSNotFound).contains(count), .malformed)
        return count
    }

    func page(_ attribute: NSAccessibility.Attribute, in range: Range<Int>) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
        let decoding = AttributeDecoding()
        let first = try page(attribute, in: range, decoding: decoding)
        switch first.observation {
        case .refused(.illegalArgument):
            let total = try count(of: attribute)
            let read =
                switch total {
                case let end? where range.contains(end): try page(attribute, in: range.lowerBound..<end, decoding: decoding)
                default: first
                }
            return .init(name: attribute, observation: read.observation, count: total, offset: range.lowerBound, truncated: read.truncated)
        default: return first
        }
    }

    func page(_ attribute: NSAccessibility.Attribute, in range: Range<Int>, decoding: AttributeDecoding) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
        let start = range.lowerBound
        try AccessibilityError.require(start >= 0, .init(.illegalArgument))
        switch range.count {
        case 0: return .init(name: attribute, observation: .value(.list(values: [])), offset: start)
        case let length:
            let (answer, values) = try readOutcome(CFArray?.none) { values in unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, start, length, &values) }
            decoding.beginField()
            let observation: AttributeObservation<AXElementHandle> =
                switch (answer, values) {
                case (.success, let values?) where CFArrayGetCount(values) > length: .malformed
                default: .init(answer: answer, raw: values, decoding: decoding)
                }
            return .init(name: attribute, observation: observation, offset: start, truncated: decoding.hasCutField)
        }
    }

    // --- [CAPABILITIES]

    package func isSettable(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Bool {
        let (status, settable) = try readOutcome(DarwinBoolean(false)) { settable in unsafe AXUIElementIsAttributeSettable(self, attribute.rawValue as CFString, &settable) }
        try status.check()
        return settable.boolValue
    }

    func attributeNames() throws(AccessibilityError) -> [NSAccessibility.Attribute] { try copyNames { list in unsafe AXUIElementCopyAttributeNames(self, &list) } }

    func parameterizedAttributeNames() throws(AccessibilityError) -> [NSAccessibility.ParameterizedAttribute] {
        try copyNames { list in unsafe AXUIElementCopyParameterizedAttributeNames(self, &list) }
    }

    func parameterizedAttributes() throws(AccessibilityError) -> Set<NSAccessibility.ParameterizedAttribute> { try Set(parameterizedAttributeNames()) }

    // --- [WRITES]

    package func set(_ attribute: NSAccessibility.Attribute, to value: AttributeValue<AXElementHandle>) throws(AccessibilityError) { try write(attribute, value.encoded()) }

    func write(_ attribute: NSAccessibility.Attribute, _ value: CFTypeRef) throws(AccessibilityError) {
        try ProcessRequests.send(self, call: .action) { AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value) }.check(call: .action)
    }

    // --- [PARAMETERIZED_ATTRIBUTES]

    func answer(to attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, call: AccessibilityCall = .read) throws(AccessibilityError) -> (answer: AXError, value: CFTypeRef?)
    { try copyValue(call: call) { value in unsafe AXUIElementCopyParameterizedAttributeValue(self, attribute.rawValue as CFString, parameter, &value) } }

    func value(_ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, call: AccessibilityCall = .read) throws(AccessibilityError) -> CFTypeRef? {
        let (answer, value) = try self.answer(to: attribute, passing: parameter, call: call)
        return try answer.answered(value, call: call)
    }

    func projectedValue<Value>(
        _ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, decoding decode: (CFTypeRef) throws(AccessibilityError) -> Value?
    ) throws(AccessibilityError) -> Value? { try value(attribute, passing: parameter).map { raw throws(AccessibilityError) in try decode(raw).required() } }

    func projectedValue<Value>(
        _ attribute: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef, projecting project: (AttributeValue<AXElementHandle>) -> Value?
    ) throws(AccessibilityError) -> Value? {
        try projectedValue(attribute, passing: parameter, decoding: { raw throws(AccessibilityError) in try project(AttributeValue.observe(raw).requiredValue()) })
    }

    // --- [ACTIONS]

    package func actions() throws(AccessibilityError) -> [NSAccessibility.Action] { try copyNames { list in unsafe AXUIElementCopyActionNames(self, &list) } }

    func description(of action: NSAccessibility.Action) throws(AccessibilityError) -> String? {
        let (answer, value) = try readOutcome(CFString?.none) { value in unsafe AXUIElementCopyActionDescription(self, action.rawValue as CFString, &value) }
        try answer.check()
        return value.map { $0 as String }
    }

    @discardableResult package func perform(_ action: NSAccessibility.Action, reportingFailure: Bool = true) throws(AccessibilityError) -> AXError {
        let result = try ProcessRequests.send(self, call: .action) { AXUIElementPerformAction(self, action.rawValue as CFString) }
        try AccessibilityError.require(!reportingFailure || result == .success, result.responseError(call: .action))
        return result
    }

    // --- [HIT_TESTING]

    func element(at point: CGPoint) throws(AccessibilityError) -> AXUIElement? {
        let (answer, element) = try readOutcome(AXUIElement?.none) { found in unsafe AXUIElementCopyElementAtPosition(self, Float(point.x), Float(point.y), &found) }
        return try answer.answered(element)
    }
}
