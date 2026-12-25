public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONEncoder {
    public convenience init(outputFormatting: OutputFormatting, dateEncodingStrategy: DateEncodingStrategy? = nil, nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy? = nil) {
        self.init()
        self.outputFormatting = outputFormatting
        self.dateEncodingStrategy = dateEncodingStrategy ?? self.dateEncodingStrategy
        self.nonConformingFloatEncodingStrategy = nonConformingFloatEncodingStrategy ?? self.nonConformingFloatEncodingStrategy
    }

    public func encodeLine(_ value: some Encodable) throws(CodingError) -> Data {
        switch outputFormatting.contains(.prettyPrinted) {
        case true: throw .prettyPrinted
        case false: try CodingError.catching { try encode(value) } + [UInt8(ascii: "\n")]
        }
    }
}

extension JSONEncoder.DateEncodingStrategy {
    public static var fractionalISO8601: Self {
        .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
    }
}

extension JSONDecoder {
    public convenience init(dateDecodingStrategy: DateDecodingStrategy, keyDecodingStrategy: KeyDecodingStrategy? = nil) {
        self.init()
        self.dateDecodingStrategy = dateDecodingStrategy
        self.keyDecodingStrategy = keyDecodingStrategy ?? self.keyDecodingStrategy
    }

    public func decodeLine<Value: Decodable>(_ type: Value.Type, from line: Data) throws(CodingError) -> Value {
        let body = line.last == UInt8(ascii: "\n") ? line.dropLast() : line
        return switch body.firstIndex(where: { byte in byte == 0 || byte == UInt8(ascii: "\n") }) {
        case let stray?: throw .unexpectedByte(body[stray], offset: body.distance(from: body.startIndex, to: stray))
        case nil where body.starts(with: [0xEF, 0xBB, 0xBF]): throw .byteOrderMark
        case nil where body.allSatisfy([UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r")].contains): throw .blankLine
        case nil:
            try CodingError.catching {
                _ = try UTF8Span(validating: body.span)
                return try decode(type, from: body)
            }
        }
    }
}
