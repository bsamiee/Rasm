public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

private func configure<Setting>(_ setting: Setting?, _ apply: (Setting) -> Void) {
    switch setting {
    case let setting?: apply(setting)
    case nil: break
    }
}

extension JSONEncoder {
    public convenience init(
        outputFormatting: OutputFormatting? = nil, dateEncodingStrategy: DateEncodingStrategy? = nil, dataEncodingStrategy: DataEncodingStrategy? = nil,
        nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy? = nil, keyEncodingStrategy: KeyEncodingStrategy? = nil, userInfo: [CodingUserInfoKey: any Sendable]? = nil
    ) {
        self.init()
        configure(outputFormatting) { self.outputFormatting = $0 }
        configure(dateEncodingStrategy) { self.dateEncodingStrategy = $0 }
        configure(dataEncodingStrategy) { self.dataEncodingStrategy = $0 }
        configure(nonConformingFloatEncodingStrategy) { self.nonConformingFloatEncodingStrategy = $0 }
        configure(keyEncodingStrategy) { self.keyEncodingStrategy = $0 }
        configure(userInfo) { self.userInfo = $0 }
    }

    public func encodeLine(_ value: some Encodable) throws(CodingError) -> Data { try line(encode(value)) }

    public func encodeLine<Value: EncodableWithConfiguration>(_ value: Value, configuration: Value.EncodingConfiguration) throws(CodingError) -> Data {
        try line(encode(value, configuration: configuration))
    }

    public func encodeLine<Value: EncodableWithConfiguration, Provider: EncodingConfigurationProviding>(_ value: Value, configuration: Provider.Type) throws(CodingError) -> Data
    where Value.EncodingConfiguration == Provider.EncodingConfiguration { try line(encode(value, configuration: configuration)) }

    private func line(_ body: @autoclosure () throws(any Error) -> Data) throws(CodingError) -> Data {
        try CodingError.require(!outputFormatting.contains(.prettyPrinted), .prettyPrinted)
        var line = try CodingError.catching(body)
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
    public convenience init(
        dateDecodingStrategy: DateDecodingStrategy? = nil, dataDecodingStrategy: DataDecodingStrategy? = nil, nonConformingFloatDecodingStrategy: NonConformingFloatDecodingStrategy? = nil,
        keyDecodingStrategy: KeyDecodingStrategy? = nil, userInfo: [CodingUserInfoKey: any Sendable]? = nil, allowsJSON5: Bool? = nil, assumesTopLevelDictionary: Bool? = nil
    ) {
        self.init()
        configure(dateDecodingStrategy) { self.dateDecodingStrategy = $0 }
        configure(dataDecodingStrategy) { self.dataDecodingStrategy = $0 }
        configure(nonConformingFloatDecodingStrategy) { self.nonConformingFloatDecodingStrategy = $0 }
        configure(keyDecodingStrategy) { self.keyDecodingStrategy = $0 }
        configure(userInfo) { self.userInfo = $0 }
        configure(allowsJSON5) { self.allowsJSON5 = $0 }
        configure(assumesTopLevelDictionary) { self.assumesTopLevelDictionary = $0 }
    }
}
