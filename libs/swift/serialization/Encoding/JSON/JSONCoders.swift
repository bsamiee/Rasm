public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONEncoder {
    public convenience init(outputFormatting: OutputFormatting, dateEncodingStrategy: DateEncodingStrategy? = nil, nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy? = nil) {
        self.init()
        self.outputFormatting = outputFormatting
        self.dateEncodingStrategy = dateEncodingStrategy ?? self.dateEncodingStrategy
        self.nonConformingFloatEncodingStrategy = nonConformingFloatEncodingStrategy ?? self.nonConformingFloatEncodingStrategy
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
}
