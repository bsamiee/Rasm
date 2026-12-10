internal import Encoding
internal import Foundation
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private enum WideScalars: Encodable, Sendable {
    case signed
    case unsigned
    case unkeyed

    func encode(to encoder: any Encoder) throws {
        switch self {
            case .signed:
                var container = encoder.singleValueContainer()
                try container.encode(Int128.min)
            case .unsigned:
                var container = encoder.singleValueContainer()
                try container.encode(UInt128.max)
            case .unkeyed:
                var container = encoder.unkeyedContainer()
                try container.encode(Int128.min)
                try container.encode(UInt128.max)
        }
    }
}

private struct TaggedPayload<Value> {
    let value: Value
}

extension TaggedPayload: Encodable where Value: Encodable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TaggedCodingKey.self)
        try container.encode("payload", forKey: .tag)
        try encoder.encodeTaggedPayload(value)
    }
}

extension TaggedPayload: Decodable where Value: Decodable {
    init(from decoder: any Decoder) throws {
        value = try decoder.decodeTaggedPayload(Value.self)
    }
}

private struct OptionalTagPayload: Codable, Equatable {
    enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case signed
        case unsigned
    }

    let tag: String?
    let signed: Int128?
    let unsigned: UInt128?
}

private struct RequiredTagPayload: Decodable {
    enum CodingKeys: String, CodingKey {
        case tag = "_tag"
    }

    let tag: String
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ContainerForwardingTests {
    @Test(arguments: [
        (WideScalars.signed, "-170141183460469231731687303715884105728"),
        (.unsigned, "340282366920938463463374607431768211455"),
        (.unkeyed, "[-170141183460469231731687303715884105728,340282366920938463463374607431768211455]"),
    ])
    private func encodesExplicitWideScalarWritesWithoutTruncation(value: WideScalars, expected: String) throws {
        let encoded = try JSONEncoder().encode(FiniteFloatEncoder(value))
        #expect(String(decoding: encoded, as: UTF8.self) == expected)
    }

    @Test(arguments: [WideScalars.signed, .unsigned, .unkeyed])
    private func rejectsWideScalarPayloads(value: WideScalars) {
        let failure = #expect(throws: EncodingError.self) {
            try JSONEncoder().encode(TaggedPayload(value: value))
        }
        switch failure {
            case .invalidValue(_, let context): #expect(context.debugDescription == "Unlabeled payload must encode a keyed container")
            case nil: break
            case let failure?: Issue.record("Expected invalidValue, found \(failure)")
        }
    }

    @Test
    func hidesDiscriminatorFromOptionalPayloadFieldsButForwardsWideValues() throws {
        let value = OptionalTagPayload(tag: nil, signed: .min, unsigned: .max)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        let encoded = try encoder.encode(TaggedPayload(value: value))
        #expect(String(decoding: encoded, as: UTF8.self) == #"{"_tag":"payload","signed":-170141183460469231731687303715884105728,"unsigned":340282366920938463463374607431768211455}"#)
        #expect(try JSONDecoder().decode(TaggedPayload<OptionalTagPayload>.self, from: encoded).value == value)
        #expect(throws: EncodingError.self) {
            try encoder.encode(TaggedPayload(value: OptionalTagPayload(tag: "spoof", signed: nil, unsigned: nil)))
        }
        let failure = #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(TaggedPayload<RequiredTagPayload>.self, from: encoded)
        }
        switch failure {
            case .keyNotFound(let key, _): #expect(key.stringValue == TaggedCodingKey.tag.stringValue)
            case nil: break
            case let failure?: Issue.record("Expected missing discriminator, found \(failure)")
        }
    }
}
