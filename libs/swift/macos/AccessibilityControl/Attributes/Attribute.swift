public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import CasePathsCore
internal import Encoding
internal import Foundation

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
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                try attribute.value(raw.observation(of: attribute.name).requiredValue(), in: element.client)
            }
        }

        public func isSettable(priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Bool {
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.isSettable(attribute.name) }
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
            try await element.reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
                try attribute.value(raw.page(attribute.name, in: range).observation.requiredValue(), in: element.client)
            }
        }

        public subscript<Item: Sendable>(_ index: Int, file: StaticString = #fileID, line: UInt = #line) -> Item where Value == [Item] {
            get async throws(AccessibilityError) {
                try AccessibilityError.require((0..<NSNotFound).contains(index), .invalidValue(.number(Double(index))).located(file: file, line: line))
                return try await self(range: index..<(index + 1), file: file, line: line).first.required(or: .absent.located(file: file, line: line))
            }
        }
    }

    public let name: NSAccessibility.Attribute
    private let decode: @Sendable (AttributeValue<Element>) -> Value?
    private let access: Access

    public init(_ name: NSAccessibility.Attribute, decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?) where Access == ReadOnly {
        (self.name, self.decode, access) = (name, decode, ReadOnly())
    }

    public init(_ name: NSAccessibility.Attribute, decoding decode: @escaping @Sendable (AttributeValue<Element>) -> Value?, encoding encode: @escaping @Sendable (Value) -> AttributeValue<Element>)
    where Access == ReadWrite<Value> { (self.name, self.decode, access) = (name, decode, ReadWrite(encode: encode)) }

    public init<Item: Sendable>(_ name: NSAccessibility.Attribute, elements decode: @escaping @Sendable (AttributeValue<Element>) -> Item?) where Value == [Item], Access == ReadOnly {
        self.init(name, decoding: Self.collectionDecoder(decode))
    }

    public init<Item: Sendable>(
        _ name: NSAccessibility.Attribute, elements decode: @escaping @Sendable (AttributeValue<Element>) -> Item?, encoding encode: @escaping @Sendable (Item) -> AttributeValue<Element>
    ) where Value == [Item], Access == ReadWrite<Value> { self.init(name, decoding: Self.collectionDecoder(decode), encoding: { .list(values: $0.map(encode)) }) }

    public init(_ name: NSAccessibility.Attribute) where Value == AttributeValue<Element>, Access == ReadWrite<Value> { self.init(name, decoding: { $0 }, encoding: { $0 }) }

    public init(_ name: NSAccessibility.Attribute, case path: CaseKeyPath<AttributeValue<Element>, Value>) where Access == ReadWrite<Value> {
        let match = AnyCasePath(path)
        self.init(name, decoding: { match.extract(from: $0) }, encoding: { match.embed($0) })
    }

    public init(_ name: NSAccessibility.Attribute) where Value: RawRepresentable<String>, Access == ReadOnly { self.init(name) { $0.text.flatMap(Value.init(rawValue:)) } }

    func value(_ value: AttributeValue<AXElementHandle>, in client: AccessibilityClient) throws(AccessibilityError) -> Value { try decode(client.bind(value)).required() }

    func decoded(_ reply: Result<AttributeValue<Element>, AccessibilityError>?, file: StaticString, line: UInt) -> Result<Value, AccessibilityError> {
        (reply ?? .failure(.missing)).flatMap { decode($0).map(Result.success) ?? .failure(.malformed) }.mapError { $0.located(file: file, line: line) }
    }

    private static func collectionDecoder<Item: Sendable>(_ decode: @escaping @Sendable (AttributeValue<Element>) -> Item?) -> @Sendable (AttributeValue<Element>) -> [Item]? {
        { value in try? value.list?.map { item throws(AccessibilityError) in try decode(item).required() } }
    }
}

extension Element {
    public struct Action: Sendable {
        public let name: NSAccessibility.Action
        public let element: Element

        public func callAsFunction(priority: AccessibilityClient.Priority = .high, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) {
            try await element.reading(priority: priority, call: .action, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in try raw.perform(name) }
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
        func value<Output>(_ reply: Result<Output, AccessibilityError>) throws(AccessibilityError) -> Output { try reply.get() }
        let replies = try await observations(repeat each attributes, priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
        return (repeat try value(each replies))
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
        func request<Output, Mode>(_ key: Attribute<Output, Mode>) { requested.append(key.name) }
        repeat request(each keys)
        let replies = try await observations(of: requested, priority: priority, timeout: timeout, retryingOmissions: retryingOmissions, file: file, line: line)
        var slots = replies.makeIterator()
        func decode<Output, Mode>(_ key: Attribute<Output, Mode>) -> Result<Output, AccessibilityError> { key.decoded(slots.next()?.observation, file: file, line: line) }
        return (repeat decode(each keys))
    }

    public func observations(
        of names: [NSAccessibility.Attribute], priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, retryingOmissions: Bool = false, file: StaticString = #fileID,
        line: UInt = #line
    ) async throws(AccessibilityError) -> [(name: NSAccessibility.Attribute, observation: Result<AttributeValue<Element>, AccessibilityError>)] {
        try await reading(priority: priority, timeout: timeout, file: file, line: line) { raw throws(AccessibilityError) in
            try raw.attributes(names, recovery: AttributeRecovery(retryingOmissions: retryingOmissions), required: []).answered().fields.map { field in
                let observation = Result { () throws(AccessibilityError) in
                    try field.error?.raise()
                    return try client.bind(field.observation.requiredValue())
                }
                return (field.name, observation.mapError { $0.located(file: file, line: line) })
            }
        }
    }
}

extension Optional {
    package func required(or failure: @autoclosure () -> AccessibilityError = .malformed) throws(AccessibilityError) -> Wrapped { try AccessibilityError.require(self, or: failure()) }
}
