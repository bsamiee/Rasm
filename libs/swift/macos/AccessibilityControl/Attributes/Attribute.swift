public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import CasePathsCore
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReadOnly: Sendable {}

public struct ReadWrite<Value: Sendable>: Sendable { let encode: @Sendable (Value) -> AttributeValue<Element> }

public struct Attribute<Value: Sendable, Access: Sendable>: Sendable {
    public struct Binding: Sendable {
        public let attribute: Attribute
        public let element: Element

        // --- [READS_AND_WRITES]

        public func callAsFunction(
            priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Value {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try decoded(raw.observeField(attribute.name, decoding: .init()))
            }
        }

        public func isSettable(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Bool {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.isSettable(attribute.name) }
        }

        public func isWritable(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Bool {
            do throws(AccessibilityError) { return try await isSettable(priority: priority, timeout: timeout, file: file, line: line) } catch where error.isUnsupportedWrite { return false }
        }

        public func callAsFunction(
            assign value: Value, priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) where Access == ReadWrite<Value> {
            try await element.reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                try raw.set(attribute.name, to: element.client.resolveHandles(in: attribute.access.encode(value), relativeTo: Element.Names.selections.contains(attribute.name) ? element : nil))
            }
        }

        // --- [COLLECTIONS]

        public func count<Item: Sendable>(
            priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Int where Value == [Item] {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.attributeCount(attribute.name) }
        }

        public func callAsFunction<Item: Sendable>(
            range: Range<Int>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Value where Value == [Item] {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try decoded(raw.page(attribute.name, in: range)) }
        }

        public func page<Item: Sendable>(
            from offset: Int = 0, limit: Int, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> (items: [Item], total: Int?, nextOffset: Int?, countError: AccessibilityError?) where Value == [Item] {
            try AccessibilityError.require((0..<NSNotFound).contains(offset) && limit >= 0 && limit <= Int.max - offset, .init(.illegalArgument).located(file: file, line: line))
            return try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                let decoding = AttributeDecoding(arrayLimit: element.client.policy.boundedValueItems)
                let width = min(limit, decoding.arrayLimit)
                let field = raw.observedField(attribute.name, offset: offset, limit: width, decoding: decoding)
                let page = try decoded(field)
                try AccessibilityError.require(limit == 0 || width > 0 || field.count == field.offset, field.countError ?? .incomplete(.array))
                return (page, field.count, field.nextOffset(requesting: width), field.countError?.located(file: file, line: line))
            }
        }

        public subscript<Item: Sendable>(_ index: Int, file: StaticString = #fileID, line: UInt = #line) -> Item where Value == [Item] {
            get async throws(AccessibilityError) {
                try AccessibilityError.require((0..<NSNotFound).contains(index), .invalidValue(.number(Double(index))).located(file: file, line: line))
                return try await element.reading(priority: .medium, timeout: nil, file: file, line: line) { raw throws(AccessibilityError) in
                    let field = try raw.page(attribute.name, in: index..<(index + 1))
                    let total = field.count == nil && field.observation.isOmitted ? try raw.count(of: attribute.name) : field.count
                    try AccessibilityError.require(total.map { index < $0 } ?? true, .absent)
                    return try decoded(field).first.required(or: .absent)
                }
            }
        }

        private func decoded(_ field: ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> Value { try attribute.value(field.requiredValue(), in: element.client) }
    }

    public let name: NSAccessibility.Attribute
    private let decode: @Sendable (AttributeValue<Element>) throws(AccessibilityError) -> Value?
    private let access: Access

    public init(_ name: NSAccessibility.Attribute, decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?) where Access == ReadOnly {
        (self.name, self.decode, access) = (name, decode, ReadOnly())
    }

    public init(_ name: NSAccessibility.Attribute, decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?, encoding encode: @escaping @Sendable (Value) -> AttributeValue<Element>)
    where Access == ReadWrite<Value> { (self.name, self.decode, access) = (name, decode, ReadWrite(encode: encode)) }

    public init<Item: Sendable>(_ name: NSAccessibility.Attribute, elements decode: @escaping @Sendable (AttributeValue<Element>) -> Item?) where Value == [Item], Access == ReadOnly {
        (self.name, self.decode, access) = (name, Self.collectionDecoder(decode), ReadOnly())
    }

    public init<Item: Sendable>(
        _ name: NSAccessibility.Attribute, elements decode: @escaping @Sendable (AttributeValue<Element>) -> Item?, encoding encode: @escaping @Sendable (Item) -> AttributeValue<Element>
    ) where Value == [Item], Access == ReadWrite<Value> { (self.name, self.decode, access) = (name, Self.collectionDecoder(decode), ReadWrite { .list(values: $0.map(encode)) }) }

    public init(_ name: NSAccessibility.Attribute) where Value == AttributeValue<Element>, Access == ReadWrite<Value> { self.init(name, decoding: { $0 }, encoding: { $0 }) }

    public init(_ name: NSAccessibility.Attribute, case path: CaseKeyPath<AttributeValue<Element>, Value>) where Access == ReadWrite<Value> {
        let match = AnyCasePath(path)
        self.init(name, decoding: { match.extract(from: $0) }, encoding: { match.embed($0) })
    }

    public init(_ name: NSAccessibility.Attribute) where Value: RawRepresentable<String>, Access == ReadOnly { self.init(name) { $0.text.flatMap(Value.init(rawValue:)) } }

    func value(_ value: AttributeValue<AXElementHandle>, in client: AccessibilityClient) throws(AccessibilityError) -> Value { try decode(client.bind(value)).required() }

    func decoded(_ reply: Result<AttributeValue<Element>, AccessibilityError>?, file: StaticString, line: UInt) -> Result<Value, AccessibilityError> {
        Result { () throws(AccessibilityError) in try decode(reply.required(or: .missing).get()).required() }.mapError { $0.located(file: file, line: line) }
    }

    private static func collectionDecoder<Item: Sendable>(_ decode: @escaping @Sendable (AttributeValue<Element>) -> Item?) -> @Sendable (AttributeValue<Element>) throws(AccessibilityError) -> [Item]?
    {
        { value throws(AccessibilityError) in
            try value.list?.map { item throws(AccessibilityError) in
                switch (decode(item), item) {
                case (let result?, _): result
                case (nil, .refused(.known(let error))): throw error.responseError()
                case (nil, .null): throw .null
                case (nil, .truncated), (nil, .unresolved): throw .incomplete(.unavailable)
                default: throw .malformed
                }
            }
        }
    }
}

extension Element {
    public struct Action: Sendable {
        public let name: NSAccessibility.Action
        public let element: Element

        public func callAsFunction(priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) {
            try await element.reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.perform(name) }
        }

        public func performIfOffered(
            priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> Bool {
            try await element.reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                try raw.actions().first { $0 == name }.map(raw.perform) != nil
            }
        }

        public func description(
            priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
        ) async throws(AccessibilityError) -> String? {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.description(of: name) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {

    // --- [BINDINGS]

    public subscript<Value, Access>(dynamicMember name: KeyPath<Names, Attribute<Value, Access>>) -> Attribute<Value, Access>.Binding { attribute(Self.names[keyPath: name]) }
    public subscript(dynamicMember name: KeyPath<Names, NSAccessibility.Action>) -> Action { action(Self.names[keyPath: name]) }

    public func attribute<Value, Access>(_ attribute: Attribute<Value, Access>) -> Attribute<Value, Access>.Binding { .init(attribute: attribute, element: self) }
    public func attribute(_ name: NSAccessibility.Attribute) -> Attribute<AttributeValue<Element>, ReadWrite<AttributeValue<Element>>>.Binding { attribute(Attribute(name)) }
    public func action(_ name: NSAccessibility.Action) -> Action { .init(name: name, element: self) }

    // --- [CAPABILITIES]

    public func attributeNames(
        priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [NSAccessibility.Attribute] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.attributeNames() }
    }

    public func parameterizedAttributeNames(
        priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [NSAccessibility.ParameterizedAttribute] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.parameterizedAttributeNames() }
    }

    public func actions(
        priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> [NSAccessibility.Action] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.actions() }
    }

    public func drawingWindow(
        priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> CGWindowID? { try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.drawingWindow() } }

    // --- [BATCH_READS]

    public func values<each Value: Sendable, each Access: Sendable>(
        _ names: repeat KeyPath<Names, Attribute<each Value, each Access>>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false,
        file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat each Value) {
        try await values(repeat Self.names[keyPath: each names], priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
    }

    public func values<each Value: Sendable, each Access: Sendable>(
        _ attributes: repeat Attribute<each Value, each Access>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false,
        file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat each Value) {
        let replies = try await observations(repeat each attributes, priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
        return (repeat try (each replies).get())
    }

    public func observations<each Value: Sendable, each Access: Sendable>(
        _ names: repeat KeyPath<Names, Attribute<each Value, each Access>>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false,
        file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat Result<each Value, AccessibilityError>) {
        try await observations(repeat Self.names[keyPath: each names], priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
    }

    public func observations<each Value: Sendable, each Access: Sendable>(
        _ keys: repeat Attribute<each Value, each Access>, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> (repeat Result<each Value, AccessibilityError>) {
        var requested: [NSAccessibility.Attribute] = []
        repeat requested.append((each keys).name)
        let replies = try await observations(of: requested, priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
        var slots = replies.makeIterator()
        return (repeat (each keys).decoded(slots.next()?.observation, file: file, line: line))
    }

    public func observations(
        of names: [NSAccessibility.Attribute], priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> [(name: NSAccessibility.Attribute, observation: Result<AttributeValue<Element>, AccessibilityError>)] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
            let fields = try raw.attributes(names, recovery: AttributeRecovery(retryingOmissions: retryingOmissions), required: []).answered().fields
            let references = OrderedSet(fields.lazy.filter { $0.error == nil && !$0.truncated }.flatMap { $0.observation.projected?.references ?? [] })
            let targets = bindings(for: references, until: ProcessRequests.deadline)
            return fields.map { field in
                let observation = Result { () throws(AccessibilityError) in
                    try field.requiredValue().map { handle throws(AccessibilityError) in try targets[handle].required(or: .system(.timedOut)).get() }
                }
                return (field.name, observation.mapError { $0.located(file: file, line: line) })
            }
        }
    }
}

extension Optional {
    package func required(or failure: @autoclosure () -> AccessibilityError = .malformed) throws(AccessibilityError) -> Wrapped { try AccessibilityError.require(self, or: failure()) }
}
