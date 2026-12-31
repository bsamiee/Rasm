public import Instrumentation

// --- [TYPES] ---------------------------------------------------------------------------

public struct EnvironmentCarrier: Extractor, Injector {
    public init() {}

    public func extract(key: String, from carrier: [String: String]) -> String? { carrier[variable(key)] }

    public func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) { carrier[variable(key)] = value }

    private func variable(_ key: String) -> String {
        let name = String(key.map { character in character.isASCII && (character.isLetter || character.isNumber) ? character : "_" }).uppercased()
        return name.first?.isNumber ?? true ? "_\(name)" : name
    }
}
