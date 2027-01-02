public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
@unsafe @preconcurrency public import CoreFoundation
internal import Encoding
public import Foundation
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterizedAttribute<Input: Sendable, Value: Sendable>: Sendable {
    public struct Accessor: Sendable {
        public let attribute: ParameterizedAttribute
        public let element: Element

        public func callAsFunction(_ input: Input) async throws(AccessibilityError) -> Value {
            try await element.access(call: attribute.call) { raw throws(AccessibilityError) in
                let reply = try raw.answer(to: attribute.name, passing: attribute.encode(input, element), call: attribute.call)
                try reply.answer.check(call: attribute.call)
                return try attribute.decoded(reply.value.required(or: .missing), on: element)
            }
        }

        public func observation(_ input: Input, projecting project: @escaping @Sendable (Value) -> AttributeValue<Element>?) async throws(AccessibilityError) -> AttributeObservation<Element> {
            try await element.access(call: attribute.call) { _ throws(AccessibilityError) in try attribute.observation(passing: input, on: element, projecting: project) }
        }
    }

    public let name: NSAccessibility.ParameterizedAttribute
    public let call: AccessibilityCall
    private let encode: @Sendable (Input, Element) throws(AccessibilityError) -> CFTypeRef
    private let decode: @Sendable (CFTypeRef, Element) throws(AccessibilityError) -> Value

    public init(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, encoding encode: @escaping @Sendable (Input, Element) throws(AccessibilityError) -> CFTypeRef,
        decoding decode: @escaping @Sendable (CFTypeRef, Element) throws(AccessibilityError) -> Value
    ) {
        (self.name, self.encode, self.decode) = (name, encode, decode)
        self.call = [.selectTextWithCriteria, .scrollToShowDescendant].contains(name) ? .action : call
    }

    init(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, requiresPeer: Bool = false, input: AttributeCodec<Input>,
        decoding decode: @escaping @Sendable (CFTypeRef, Element) throws(AccessibilityError) -> Value
    ) {
        self.init(
            name, call: call,
            encoding: { value, element throws(AccessibilityError) in try element.client.resolveHandles(in: input.encode(value, element), relativeTo: requiresPeer ? element : nil).encoded() },
            decoding: decode)
    }

    public init(_ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, requiresPeer: Bool = false, input: AttributeCodec<Input>, output: AttributeCodec<Value>) {
        self.init(
            name, call: call, requiresPeer: requiresPeer, input: input,
            decoding: { value, element throws(AccessibilityError) in try output.decode(element.bind(AttributeValue.observe(value).requiredValue()), element) })
    }

    public init(_ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read, requiresPeer: Bool = false) where Input: AttributeCodable, Value: AttributeCodable {
        self.init(name, call: call, requiresPeer: requiresPeer, input: .standard, output: .standard)
    }

    package func value(passing input: Input, on target: Element) throws(AccessibilityError) -> Value? {
        try target.rawValue.value(name, passing: encode(input, target), call: call).map { raw throws(AccessibilityError) in try decoded(raw, on: target) }
    }

    private func decoded(_ value: CFTypeRef, on target: Element) throws(AccessibilityError) -> Value {
        try AccessibilityError.require(CFGetTypeID(value) != CFNullGetTypeID(), .null)
        return try decode(value, target)
    }

    package func observation(passing input: Input, on target: Element, projecting project: (Value) -> AttributeValue<Element>?) throws(AccessibilityError) -> AttributeObservation<Element> {
        let parameter = try encode(input, target)
        do throws(AccessibilityError) {
            return switch try target.rawValue.answer(to: name, passing: parameter, call: call) {
            case (.success, nil): .missing
            case (.success, let value?) where CFGetTypeID(value) == CFNullGetTypeID(): .null
            case (.success, let value?): try project(decode(value, target)).map(AttributeObservation.value) ?? .refused(.noValue)
            case (.cannotComplete, _) where call == .action: throw .unansweredMayHaveRun
            case (.cannotComplete, _): .unanswered
            case (let status, _): .refused(status)
            }
        } catch where error == .malformed { return .malformed }
    }
}

@MemberwiseInit(.public) public struct TextSelectionCriteria: Sendable {
    public enum Activity: Sendable {
        case select
        case replace(with: String)
        case capitalize, lowercase, uppercase
    }
    public enum AmbiguityResolution: Sendable { case closestToSelection, closestAfterSelection, closestBeforeSelection }

    public var searchStrings: [String]
    public var activity: Activity = .select
    public var ambiguityResolution: AmbiguityResolution = .closestToSelection

    fileprivate var parameter: AttributeValue<AXElementHandle> {
        let (operation, replacement): (String?, String?) =
            switch activity {
            case .select: (nil, nil)
            case .replace(let text): (kAXSelectTextActivityFindAndReplace, text)
            case .capitalize: (kAXSelectTextActivityFindAndCapitalize, nil)
            case .lowercase: (kAXSelectTextActivityFindAndLowercase, nil)
            case .uppercase: (kAXSelectTextActivityFindAndUppercase, nil)
            }
        let resolution: String? =
            switch ambiguityResolution {
            case .closestToSelection: nil
            case .closestAfterSelection: kAXSelectTextAmbiguityResolutionClosestAfterSelection
            case .closestBeforeSelection: kAXSelectTextAmbiguityResolutionClosestBeforeSelection
            }
        let choices = [kAXSelectTextActivityKey: operation, kAXSelectTextReplacementStringKey: replacement, kAXSelectTextAmbiguityResolutionKey: resolution]
        var fields: [String: AttributeValue<AXElementHandle>] = choices.compactMapValues { $0.map(AttributeValue.text(value:)) }
        fields[kAXSelectTextSearchStringsKey] = .list(values: searchStrings.map(AttributeValue.text(value:)))
        return .record(fields: fields)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element.Names {

    // --- [TEXT]

    public var attributedStringForRange: ParameterizedAttribute<Range<Int>, AttributedText<Element>> { .init(.attributedStringForRange) }
    public var boundsForRange: ParameterizedAttribute<Range<Int>, CGRect> { .init(.boundsForRange) }
    public var lineForIndex: ParameterizedAttribute<Int, Int> { .init(.lineForIndex, input: .index, output: .index) }
    public var rangeForIndex: ParameterizedAttribute<Int, Range<Int>> { .init(.rangeForIndex, input: .index, output: .standard) }
    public var rangeForLine: ParameterizedAttribute<Int, Range<Int>> { .init(.rangeForLine, input: .index, output: .standard) }
    public var rangeForPosition: ParameterizedAttribute<CGPoint, Range<Int>> { .init(.rangeForPosition) }
    public var rtfForRange: ParameterizedAttribute<Range<Int>, Data> { .init(.rtfForRange) }
    public var stringForRange: ParameterizedAttribute<Range<Int>, String> { .init(.stringForRange) }
    public var styleRangeForIndex: ParameterizedAttribute<Int, Range<Int>> { .init(.styleRangeForIndex, input: .index, output: .standard) }

    // --- [RELATIONSHIPS]

    public var cellForColumnAndRow: ParameterizedAttribute<(column: Int, row: Int), Element> {
        .init(
            .cellForColumnAndRow,
            input: .init(encoding: { cell, element throws(AccessibilityError) in
                .list(values: try [cell.column, cell.row].map { index throws(AccessibilityError) in try AttributeCodec<Int>.index.encode(index, element) })
            }), output: .standard)
    }

    public var indexForChildUIElement: ParameterizedAttribute<Element, Int?> { .init(.indexForChildUIElementAttribute, requiresPeer: true, input: .standard, output: .offset) }
    public var indexForChildUIElementInNavigationOrder: ParameterizedAttribute<Element, Int?> {
        .init(.indexForChildUIElementInNavigationOrderAttribute, requiresPeer: true, input: .standard, output: .offset)
    }

    // --- [GEOMETRY]

    public var convertRelativeFrame: ParameterizedAttribute<CGRect, CGRect> { .init(.init(rawValue: kAXConvertRelativeFrameParameterizedAttribute)) }
    public var layoutPointForScreenPoint: ParameterizedAttribute<CGPoint, CGPoint> { .init(.layoutPointForScreenPoint) }
    public var layoutSizeForScreenSize: ParameterizedAttribute<CGSize, CGSize> { .init(.layoutSizeForScreenSize) }
    public var screenPointForLayoutPoint: ParameterizedAttribute<CGPoint, CGPoint> { .init(.screenPointForLayoutPoint) }
    public var screenSizeForLayoutSize: ParameterizedAttribute<CGSize, CGSize> { .init(.screenSizeForLayoutSize) }
}

extension Element {

    // --- [PARAMETERIZED_ATTRIBUTES]

    public subscript<Input, Value>(dynamicMember name: KeyPath<Names, ParameterizedAttribute<Input, Value>>) -> ParameterizedAttribute<Input, Value>.Accessor {
        parameterizedAttribute(Self.names[keyPath: name])
    }

    public func parameterizedAttribute<Input, Value>(_ attribute: ParameterizedAttribute<Input, Value>) -> ParameterizedAttribute<Input, Value>.Accessor { .init(attribute: attribute, element: self) }

    public func parameterizedAttribute(
        _ name: NSAccessibility.ParameterizedAttribute, call: AccessibilityCall = .read
    ) -> ParameterizedAttribute<AttributeValue<Element>, AttributeValue<Element>>.Accessor { parameterizedAttribute(.init(name, call: call)) }

    // --- [COMMANDS]

    public func scrollToShow(_ descendant: Element) async throws(AccessibilityError) {
        try await access(call: .action) { raw throws(AccessibilityError) in
            try raw.answer(to: .scrollToShowDescendant, passing: descendant.handle(in: client, relativeTo: self).element, call: .action).answer.check(call: .action)
        }
    }

    @discardableResult public func selectText(_ criteria: TextSelectionCriteria) async throws(AccessibilityError) -> String? {
        try await access(call: .action) { raw throws(AccessibilityError) in
            try AccessibilityError.require(raw.parameterizedAttributeNames().contains(.selectTextWithCriteria), .unsupported)
            return try raw.unprotected(call: .action) { () throws(AccessibilityError) in
                let (answer, selected) = try raw.answer(to: .selectTextWithCriteria, passing: criteria.parameter.encoded(), call: .action)
                try answer.check(call: .action)
                return selected as? String
            }.required(or: .unsupported)
        }
    }
}
