public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONEncoder {
    public convenience init(outputFormatting: OutputFormatting = [], dateEncodingStrategy: DateEncodingStrategy? = nil, nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy? = nil) {
        self.init()
        self.outputFormatting = outputFormatting
        self.dateEncodingStrategy = dateEncodingStrategy ?? self.dateEncodingStrategy
        self.nonConformingFloatEncodingStrategy = nonConformingFloatEncodingStrategy ?? self.nonConformingFloatEncodingStrategy
    }

    public func encodeLine(_ value: some Encodable) throws(CodingError) -> Data {
        try CodingError.require(!outputFormatting.contains(.prettyPrinted), .prettyPrinted)
        var line = try CodingError.catching { try encode(value) }
        line.append(UInt8(ascii: "\n"))
        return line
    }
}

extension JSONEncoder.DateEncodingStrategy {
    public static var fractionalISO8601: Self {
        .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(date.formatted(.fractionalISO8601))
        }
    }
}

extension JSONDecoder {
    public convenience init(dateDecodingStrategy: DateDecodingStrategy? = nil, keyDecodingStrategy: KeyDecodingStrategy? = nil, allowsJSON5: Bool? = nil) {
        self.init()
        self.dateDecodingStrategy = dateDecodingStrategy ?? self.dateDecodingStrategy
        self.keyDecodingStrategy = keyDecodingStrategy ?? self.keyDecodingStrategy
        self.allowsJSON5 = allowsJSON5 ?? self.allowsJSON5
    }
}
