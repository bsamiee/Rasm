public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONEncoder {
    public convenience init(outputFormatting: OutputFormatting, dateEncodingStrategy: DateEncodingStrategy? = nil) {
        self.init()
        self.outputFormatting = outputFormatting
        switch dateEncodingStrategy {
        case let strategy?: self.dateEncodingStrategy = strategy
        case nil: break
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
        switch keyDecodingStrategy {
        case let strategy?: self.keyDecodingStrategy = strategy
        case nil: break
        }
    }
}
