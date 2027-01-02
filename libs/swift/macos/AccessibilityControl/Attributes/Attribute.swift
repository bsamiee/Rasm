public import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Attribute<Value: Sendable>: Sendable {
    public struct Accessor: Sendable {
        public let attribute: Attribute
        public let element: Element

        // --- [READS_AND_WRITES]

        public func callAsFunction() async throws(AccessibilityError) -> Value {
            try await element.access { raw throws(AccessibilityError) in try decoded(raw.observeField(attribute.name, decoding: .init())) }
        }

        public func callAsFunction(assign value: Value) async throws(AccessibilityError) {
            try await element.access(call: .action) { raw throws(AccessibilityError) in
                let proposed = try attribute.codec.encode(value, element)
                try raw.set(attribute.name, to: element.client.resolveHandles(in: proposed, relativeTo: attribute.requiresPeer ? element : nil))
            }
        }

        public func isSettable() async throws(AccessibilityError) -> Bool { try await element.access { raw throws(AccessibilityError) in try raw.isSettable(attribute.name) } }

        public func isWritable() async throws(AccessibilityError) -> Bool { do throws(AccessibilityError) { return try await isSettable() } catch where error.isUnsupportedWrite { return false } }

        // --- [COLLECTIONS]

        public func count<Item: Sendable>() async throws(AccessibilityError) -> Int where Value == [Item] {
            try await element.access { raw throws(AccessibilityError) in try raw.attributeCount(attribute.name) }
        }

        public func callAsFunction<Item: Sendable>(range: Range<Int>) async throws(AccessibilityError) -> Value where Value == [Item] {
            try await element.access { raw throws(AccessibilityError) in try decoded(raw.page(attribute.name, in: range)) }
        }

        public func callAsFunction<Item: Sendable>(at index: Int) async throws(AccessibilityError) -> Item where Value == [Item] {
            try AccessibilityError.require((0..<NSNotFound).contains(index), .invalidValue(.number(Double(index))))
            return try await element.access { raw throws(AccessibilityError) in
                let field = try raw.page(attribute.name, in: index..<(index + 1))
                let total = field.count == nil && field.observation.isOmitted ? try raw.count(of: attribute.name) : field.count
                try AccessibilityError.require(total.map { index < $0 } ?? true, .absent)
                return try decoded(field).first.required(or: .absent)
            }
        }

        private func decoded(_ field: ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> Value { try attribute.value(field.requiredValue(), on: element) }
    }

    public let name: NSAccessibility.Attribute
    let codec: AttributeCodec<Value>
    let requiresPeer: Bool

    public init(_ name: NSAccessibility.Attribute, _ codec: AttributeCodec<Value>, requiresPeer: Bool = false) { (self.name, self.codec, self.requiresPeer) = (name, codec, requiresPeer) }

    public init(_ name: NSAccessibility.Attribute, requiresPeer: Bool = false) where Value: AttributeCodable { self.init(name, .standard, requiresPeer: requiresPeer) }

    func decoded(_ reply: Result<AttributeValue<Element>, AccessibilityError>?, on target: Element) -> Result<Value, AccessibilityError> {
        Result { () throws(AccessibilityError) in try codec.decode(reply.required(or: .missing).get(), target) }
    }

    func value(_ value: AttributeValue<AXElementHandle>, on target: Element) throws(AccessibilityError) -> Value { try codec.decode(target.bind(value), target) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {

    // --- [ATTRIBUTES]

    public subscript<Value>(dynamicMember name: KeyPath<Names, Attribute<Value>>) -> Attribute<Value>.Accessor { attribute(Self.names[keyPath: name]) }

    public func attribute<Value>(_ attribute: Attribute<Value>) -> Attribute<Value>.Accessor { .init(attribute: attribute, element: self) }
    public func attribute(_ name: NSAccessibility.Attribute) -> Attribute<AttributeValue<Element>>.Accessor { attribute(Attribute(name)) }

    public func observations<each Value: Sendable>(
        _ names: repeat KeyPath<Names, Attribute<each Value>>, options: AXCopyMultipleAttributeOptions = [], retryingOmissions: Bool = false
    ) async throws(AccessibilityError) -> (repeat Result<each Value, AccessibilityError>) {
        var requested: [NSAccessibility.Attribute] = []
        repeat requested.append(Self.names[keyPath: each names].name)
        let replies = try await observations(of: requested, options: options, retryingOmissions: retryingOmissions)
        var slots = replies.makeIterator()
        return (repeat Self.names[keyPath: each names].decoded(slots.next()?.observation, on: self))
    }

    public func observations(
        of names: [NSAccessibility.Attribute], options: AXCopyMultipleAttributeOptions = [], retryingOmissions: Bool = false
    ) async throws(AccessibilityError) -> [(name: NSAccessibility.Attribute, observation: Result<AttributeValue<Element>, AccessibilityError>)] {
        try await access { raw throws(AccessibilityError) in
            let fields = try raw.attributes(names, recovery: AttributeRecovery(retryingOmissions: retryingOmissions), required: [], options: options).answered().fields
            let references = OrderedSet(fields.lazy.filter { $0.error == nil && !$0.truncated }.flatMap { $0.observation.projected?.references ?? [] })
            let targets = bindings(for: references, until: ProcessRequests.deadline)
            return fields.map { field in
                let observation = Result { () throws(AccessibilityError) in
                    try field.requiredValue().map { handle throws(AccessibilityError) in try targets[handle].required(or: .system(.timedOut)).get() }
                }
                return (field.name, observation)
            }
        }
    }

    // --- [ACTIONS]

    @discardableResult public func perform(_ action: NSAccessibility.Action, ifOffered isOptional: Bool = false) async throws(AccessibilityError) -> Bool {
        try await access(call: .action) { raw throws(AccessibilityError) in
            let isOffered = try isOptional ? raw.actions().contains(action) : true
            return try isOffered ? raw.perform(action) == .success : false
        }
    }

    public func description(of action: NSAccessibility.Action) async throws(AccessibilityError) -> String? { try await access { raw throws(AccessibilityError) in try raw.description(of: action) } }

    // --- [CAPABILITIES]

    public func attributeNames() async throws(AccessibilityError) -> [NSAccessibility.Attribute] { try await access { raw throws(AccessibilityError) in try raw.attributeNames() } }

    public func parameterizedAttributeNames() async throws(AccessibilityError) -> [NSAccessibility.ParameterizedAttribute] {
        try await access { raw throws(AccessibilityError) in try raw.parameterizedAttributeNames() }
    }

    public func actions() async throws(AccessibilityError) -> [NSAccessibility.Action] { try await access { raw throws(AccessibilityError) in try raw.actions() } }

    public func drawingWindow() async throws(AccessibilityError) -> CGWindowID? { try await access { raw throws(AccessibilityError) in try raw.drawingWindow() } }
}

extension Optional {
    package func required(or failure: @autoclosure () -> AccessibilityError = .malformed) throws(AccessibilityError) -> Wrapped { try AccessibilityError.require(self, or: failure()) }
}
