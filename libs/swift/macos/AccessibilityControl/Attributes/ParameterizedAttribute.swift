public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency public import CoreFoundation
public import Foundation
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterizedAttribute<Input: Sendable, Value: Sendable>: Sendable {
    public struct Binding: Sendable {
        public let attribute: ParameterizedAttribute
        public let element: Element

        public func callAsFunction(
            _ input: Input, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Value {
            try await element.reading(priority: priority, call: attribute.call, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                try attribute.value(passing: input, reading: raw, on: element, requiringValue: true).required(or: .absent)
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
            name, call: call,
            encoding: { input, element throws(AccessibilityError) in
                try element.client.resolveHandles(in: encode(input)).accessibility.required(or: .init(.illegalArgument, process: element.process?.pid))
            },
            decoding: { value, element throws(AccessibilityError) in
                let read = try AttributeValue.observe(value).requiredValue(process: element.process?.pid)
                return try decode(element.client.bind(read)).required()
            })
    }

    public init(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, encoding encode: @escaping @Sendable (Input, Element) throws(AccessibilityError) -> CFTypeRef,
        decoding decode: @escaping @Sendable (CFTypeRef, Element) throws(AccessibilityError) -> Value
    ) {
        (self.name, self.encode, self.decode) = (name, encode, decode)
        self.call =
            switch name {
            case .selectTextWithCriteria, .scrollToShowDescendant: .action
            default: call
            }
    }

    fileprivate init(indexOfChild name: NSAccessibility.ParameterizedAttribute) where Input == Element, Value == Int? {
        self.init(
            name, encoding: { child, receiver throws(AccessibilityError) in try child.handle(in: receiver.client, relativeTo: receiver).element },
            decoding: { raw, receiver throws(AccessibilityError) in
                let value = try AttributeValue.observe(raw).requiredValue(process: receiver.process?.pid)
                return switch value.integer ?? value.real.flatMap(Int.init(exactly:)) {
                case .some(-1): nil
                default: try value.index.required()
                }
            })
    }

    package func value(passing input: Input, on target: Element) throws(AccessibilityError) -> Value? { try value(passing: input, reading: target.rawValue, on: target, requiringValue: false) }

    package func observation(
        passing input: Input, on target: Element, projecting project: @Sendable (Value) -> AttributeValue<Element>?
    ) throws(AccessibilityError) -> AttributeObservation<Element> {
        let (status, raw) = try target.rawValue.answer(to: name, passing: encode(input, target), call: call)
        switch (status, raw) {
        case (.success, nil): return .missing
        case (.success, let value?) where CFGetTypeID(value) == CFNullGetTypeID(): return .null
        case (.success, let value?) where CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType(unsafe unsafeDowncast(value, to: AXValue.self)) == .axError:
            return switch AttributeValue.observe(value) {
            case .refused(let answer): .refused(answer)
            case .unanswered: .unanswered
            default: .malformed
            }
        case (.success, let value?):
            do throws(AccessibilityError) { return try project(decode(value, target)).map(AttributeObservation.value) ?? .refused(.noValue) } catch where error.cause == .malformed {
                return .malformed
            }
        case (.cannotComplete, _): return .unanswered
        case (let answer, _): return .refused(answer)
        }
    }

    private func value(passing input: Input, reading raw: AXUIElement, on target: Element, requiringValue: Bool) throws(AccessibilityError) -> Value? {
        try raw.projectedValue(name, passing: encode(input, target), call: call, requiringValue: requiringValue) { value throws(AccessibilityError) in .some(try decode(value, target)) }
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
    public subscript<Input, Value>(dynamicMember name: KeyPath<Names, ParameterizedAttribute<Input, Value>>) -> ParameterizedAttribute<Input, Value>.Binding {
        parameterizedAttribute(Self.names[keyPath: name])
    }

    public func parameterizedAttribute<Input, Value>(_ attribute: ParameterizedAttribute<Input, Value>) -> ParameterizedAttribute<Input, Value>.Binding { .init(attribute: attribute, element: self) }

    public func parameterizedAttribute(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read
    ) -> ParameterizedAttribute<AttributeValue<Element>, AttributeValue<Element>>.Binding { parameterizedAttribute(.init(name, call: call, encoding: { $0 }, decoding: { $0 })) }
}

extension AXUIElement {
    func projectedValue<Value>(
        _ name: NSAccessibility.ParameterizedAttribute, passing input: CFTypeRef, projecting project: (AttributeValue<AXElementHandle>) -> Value?
    ) throws(AccessibilityError) -> Value? {
        try projectedValue(name, passing: input, decoding: { raw throws(AccessibilityError) in try project(AttributeValue.observe(raw).requiredValue(process: process)) })
    }

    func projectedValue<Value>(
        _ name: NSAccessibility.ParameterizedAttribute, passing input: CFTypeRef, call: AccessibilityCall = .read, requiringValue: Bool = false,
        decoding decode: (CFTypeRef) throws(AccessibilityError) -> Value?
    ) throws(AccessibilityError) -> Value? {
        switch (try answer(to: name, passing: input, call: call), call, requiringValue) {
        case ((.success, let value?), _, _): .some(try decode(value).required())
        case ((.success, nil), _, _): throw .missing
        case ((let status, _), .read, false) where status.isAbsent: nil
        case ((let status, _), _, _): throw AccessibilityError(status, process: process, call: call)
        }
    }
}

extension AttributeValue {
    fileprivate static func indexParameter(_ index: Int) -> Self {
        switch index {
        case 0..<NSNotFound: .integer(value: index)
        default: .malformed
        }
    }
}
