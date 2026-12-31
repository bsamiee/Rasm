public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency public import CoreFoundation
internal import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterizedAttribute<Input: Sendable, Value: Sendable>: Sendable {
    public struct Binding: Sendable {
        public let attribute: ParameterizedAttribute
        public let element: Element

        public func callAsFunction(
            _ input: Input, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Value {
            try await element.reading(priority: priority, call: attribute.call, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                let reply = try raw.answer(to: attribute.name, passing: attribute.encode(input, element), call: attribute.call)
                try reply.answer.check(call: attribute.call)
                return try attribute.decode(reply.value.required(or: .missing), element)
            }
        }
    }

    public let name: NSAccessibility.ParameterizedAttribute
    public let call: AccessibilityCall
    private let encode: @Sendable (Input, Element) throws(AccessibilityError) -> CFTypeRef
    private let decode: @Sendable (CFTypeRef, Element) throws(AccessibilityError) -> Value

    public init(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, encoding encode: @escaping @Sendable (Input) -> AttributeValue<Element>,
        decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?
    ) {
        self.init(
            name, call: call, encoding: { input, element throws(AccessibilityError) in try element.client.resolveHandles(in: encode(input)).accessibility.required(or: .init(.illegalArgument)) },
            decoding: { value, element throws(AccessibilityError) in try decode(element.client.bind(AttributeValue.observe(value).requiredValue())).required() })
    }

    public init(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, encoding encode: @escaping @Sendable (Input, Element) throws(AccessibilityError) -> CFTypeRef,
        decoding decode: @escaping @Sendable (CFTypeRef, Element) throws(AccessibilityError) -> Value
    ) {
        (self.name, self.encode, self.decode) = (name, encode, decode)
        self.call = [.selectTextWithCriteria, .scrollToShowDescendant].contains(name) ? .action : call
    }

    fileprivate init(indexOfChild name: NSAccessibility.ParameterizedAttribute) where Input == Element, Value == Int? {
        self.init(
            name, encoding: { child, receiver throws(AccessibilityError) in try child.handle(in: receiver.client, relativeTo: receiver).element },
            decoding: { raw, _ throws(AccessibilityError) in
                let value = try AttributeValue.observe(raw).requiredValue()
                let position = value.integer ?? value.real.flatMap(Int.init(exactly:))
                return position == -1 ? nil : try value.index.required()
            })
    }

    package func value(passing input: Input, on target: Element) throws(AccessibilityError) -> Value? {
        try target.rawValue.value(name, passing: encode(input, target), call: call).map { raw throws(AccessibilityError) in try decode(raw, target) }
    }

    package func observation(passing input: Input, on target: Element, projecting project: @Sendable (Value) -> AttributeValue<Element>?) throws(AccessibilityError) -> AttributeObservation<Element> {
        let reply = try target.rawValue.answer(to: name, passing: encode(input, target), call: call)
        let isRefusal = reply.value.map { CFGetTypeID($0) == CFNullGetTypeID() || AXValue.decode($0).map(AXValueGetType) == .axError } ?? true
        switch reply.value {
        case let value? where reply.answer == .success && !isRefusal:
            do throws(AccessibilityError) { return try project(decode(value, target)).map(AttributeObservation.value) ?? .refused(.noValue) } catch where error.cause == .malformed {
                return .malformed
            }
        default:
            let refusal = AttributeObservation(answer: reply.answer, raw: reply.value)
            try AccessibilityError.require(call == .read || refusal != .unanswered, .unansweredMayHaveRun)
            return refusal.compactMap { _ in nil }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element.Names {

    // --- [TEXT]

    public var attributedStringForRange: ParameterizedAttribute<Range<Int>, AttributedText<Element>> {
        .init(.attributedStringForRange, encoding: AttributeValue.characterRange(_:), decoding: \.attributedText)
    }

    public var boundsForRange: ParameterizedAttribute<Range<Int>, CGRect> { .init(.boundsForRange, encoding: AttributeValue.characterRange(_:), decoding: \.rect) }
    public var lineForIndex: ParameterizedAttribute<Int, Int> { .init(.lineForIndex, encoding: AttributeValue.indexParameter(_:), decoding: \.index) }
    public var rangeForIndex: ParameterizedAttribute<Int, Range<Int>> { .init(.rangeForIndex, encoding: AttributeValue.indexParameter(_:), decoding: \.characterRange) }
    public var rangeForLine: ParameterizedAttribute<Int, Range<Int>> { .init(.rangeForLine, encoding: AttributeValue.indexParameter(_:), decoding: \.characterRange) }
    public var rangeForPosition: ParameterizedAttribute<CGPoint, Range<Int>> { .init(.rangeForPosition, encoding: AttributeValue.point(value:), decoding: \.characterRange) }
    public var rtfForRange: ParameterizedAttribute<Range<Int>, Data> { .init(.rtfForRange, encoding: AttributeValue.characterRange(_:), decoding: \.data) }
    public var stringForRange: ParameterizedAttribute<Range<Int>, String> { .init(.stringForRange, encoding: AttributeValue.characterRange(_:), decoding: \.text) }
    public var styleRangeForIndex: ParameterizedAttribute<Int, Range<Int>> { .init(.styleRangeForIndex, encoding: AttributeValue.indexParameter(_:), decoding: \.characterRange) }

    // --- [RELATIONSHIPS]

    public var cellForColumnAndRow: ParameterizedAttribute<(column: Int, row: Int), Element> {
        .init(.cellForColumnAndRow, encoding: { .list(values: [.indexParameter($0.column), .indexParameter($0.row)]) }, decoding: \.element)
    }

    public var indexForChildUIElement: ParameterizedAttribute<Element, Int?> { .init(indexOfChild: .indexForChildUIElementAttribute) }
    public var indexForChildUIElementInNavigationOrder: ParameterizedAttribute<Element, Int?> { .init(indexOfChild: .indexForChildUIElementInNavigationOrderAttribute) }

    // --- [GEOMETRY]

    public var convertRelativeFrame: ParameterizedAttribute<CGRect, CGRect> {
        .init(.init(rawValue: kAXConvertRelativeFrameParameterizedAttribute), encoding: AttributeValue.rect(value:), decoding: \.rect)
    }

    public var layoutPointForScreenPoint: ParameterizedAttribute<CGPoint, CGPoint> { .init(.layoutPointForScreenPoint, encoding: AttributeValue.point(value:), decoding: \.point) }
    public var layoutSizeForScreenSize: ParameterizedAttribute<CGSize, CGSize> { .init(.layoutSizeForScreenSize, encoding: AttributeValue.size(value:), decoding: \.size) }
    public var screenPointForLayoutPoint: ParameterizedAttribute<CGPoint, CGPoint> { .init(.screenPointForLayoutPoint, encoding: AttributeValue.point(value:), decoding: \.point) }
    public var screenSizeForLayoutSize: ParameterizedAttribute<CGSize, CGSize> { .init(.screenSizeForLayoutSize, encoding: AttributeValue.size(value:), decoding: \.size) }
}

extension Element {

    // --- [BINDINGS]

    public subscript<Input, Value>(dynamicMember name: KeyPath<Names, ParameterizedAttribute<Input, Value>>) -> ParameterizedAttribute<Input, Value>.Binding {
        parameterizedAttribute(Self.names[keyPath: name])
    }

    public func parameterizedAttribute<Input, Value>(_ attribute: ParameterizedAttribute<Input, Value>) -> ParameterizedAttribute<Input, Value>.Binding { .init(attribute: attribute, element: self) }

    public func parameterizedAttribute(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read
    ) -> ParameterizedAttribute<AttributeValue<Element>, AttributeValue<Element>>.Binding { parameterizedAttribute(.init(name, call: call, encoding: { $0 }, decoding: { $0 })) }

    // --- [COMMANDS]

    public func scrollToShow(
        _ descendant: Element, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) {
        try await reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
            try raw.perform(.scrollToShowDescendant, passing: descendant.handle(in: client, relativeTo: self).element)
        }
    }

    public func selectText(
        matching strings: [String], priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) {
        try await reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
            try AccessibilityError.require(raw.parameterizedAttributes().contains(.selectTextWithCriteria), .unsupported)
            try raw.unprotected(call: .action) { () throws(AccessibilityError) in try raw.perform(.selectTextWithCriteria, passing: ["AXSelectTextSearchStrings": strings] as CFDictionary) }.required(
                or: .unsupported)
        }
    }
}

extension AXUIElement {
    fileprivate func perform(_ name: NSAccessibility.ParameterizedAttribute, passing parameter: CFTypeRef) throws(AccessibilityError) {
        try answer(to: name, passing: parameter, call: .action).answer.check(call: .action)
    }
}

extension AttributeValue { fileprivate static func indexParameter(_ index: Int) -> Self { (0..<NSNotFound).contains(index) ? .integer(value: index) : .malformed } }
