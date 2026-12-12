internal import CasePathsCore
package import Configuration
package import Foundation
package import Logging
internal import OrderedCollections
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct AppIdentity: Sendable {
    package final class UnrecognizedSettings: AccessReporter {
        private let raw: ConfigReader
        private let state = Mutex<(reports: OrderedDictionary<String, Logging.Logger.Metadata>, logged: Int, accepted: [AbsoluteConfigKey: [String]])>(([:], 0, [:]))

        fileprivate init(raw: ConfigReader) { self.raw = raw }

        package func key(_ key: ConfigKey, accepting values: [String]) -> ConfigKey {
            state.withLock { state in state.accepted[AbsoluteConfigKey(key)] = values }
            return key
        }

        package func report(_ event: AccessEvent) {
            let key = event.metadata.key
            let failure: (cause: any Error, accepted: [String]?)? =
                switch (event.providerResults.last?.result[case: \.failure], event.conversionError) {
                case let (mismatch?, _): (mismatch, nil)
                case let (nil, conversion?): (conversion, state.withLock { state in state.accepted[key] })
                case (nil, nil): nil
                }
            _ = failure.map { failure in
                add(
                    variable: key.description, value: raw.string(forKey: ConfigKey(key.components)) ?? String(describing: failure.cause),
                    accepted: failure.accepted ?? [event.metadata.valueType.rawValue])
            }
        }

        package func add(variable: String, value: String, accepted: [String]) {
            state.withLock { state in
                state.reports.merge([variable: ["variable": .string(variable), "value": .string(value), "accepted": .string(accepted.joined(separator: ", "))]]) { first, _ in first }
            }
        }

        package func log(to logger: Logging.Logger) {
            state.withLock { state in state.reports.values.dropFirst(exchange(&state.logged, with: state.reports.count)) }.forEach { metadata in
                logger.warning("Setting value unrecognized, default stands", metadata: metadata)
            }
        }
    }

    package static let current = Self()

    package let identifier: String
    package let version: String?
    package let build: String?
    package let logs: URL
    package let state: URL
    package let settings: ConfigReader
    package let unrecognized: UnrecognizedSettings
    private let stored: MutableInMemoryProvider

    package var preferences: [AbsoluteConfigKey: ConfigValue] { UserDefaults.standard.configValues(of: identifier) }

    private init() {
        let bundle = Bundle.main
        let identifier = bundle.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let name = identifier.split(separator: ".").last.map(String.init) ?? identifier
        let stored = MutableInMemoryProvider(name: identifier, initialValues: UserDefaults.standard.configValues(of: identifier))
        let providers: [any ConfigProvider] = [EnvironmentVariablesProvider().prefixKeys(with: [name]), stored]
        let unrecognized = UnrecognizedSettings(raw: ConfigReader(providers: providers))
        let settings = ConfigReader(providers: providers, accessReporter: unrecognized)
        self.identifier = identifier
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        build = bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        logs =
            settings.string(forKey: "output.dir").map { path in URL(filePath: path, directoryHint: .isDirectory).appending(components: name, "logs", directoryHint: .isDirectory) }
            ?? .libraryDirectory.appending(components: "Logs", identifier, directoryHint: .isDirectory)
        state =
            settings.string(forKey: "state.dir").map { path in URL(filePath: path, directoryHint: .isDirectory) }
            ?? .applicationSupportDirectory.appending(path: identifier, directoryHint: .isDirectory)
        self.settings = settings
        self.unrecognized = unrecognized
        self.stored = stored
    }

    package func store(_ value: any Sendable?, forKey key: ConfigKey) {
        UserDefaults.standard.set(value, forKey: key.description)
        syncPreferences()
    }

    package func syncPreferences() { stored.withValues { values in values = preferences } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UserDefaults {
    fileprivate func configValues(of domain: String) -> [AbsoluteConfigKey: ConfigValue] {
        Dictionary(
            (persistentDomain(forName: domain) ?? [:]).compactMap { key, value -> (AbsoluteConfigKey, ConfigValue)? in
                let content: ConfigContent? =
                    switch value {
                    case let text as String: .string(text)
                    case let texts as [String]: .stringArray(texts)
                    case let data as Data: .bytes(Array(data))
                    case let chunks as [Data]: .byteChunkArray(chunks.map { chunk in Array(chunk) })
                    case let date as Date: .int(date.configInt)
                    case let dates as [Date]: .intArray(dates.map(\.configInt))
                    case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
                    case let number as NSNumber where CFNumberIsFloatType(number): .double(number.doubleValue)
                    case let number as NSNumber: .int(number.intValue)
                    case let numbers as [NSNumber] where numbers.allSatisfy({ number in CFGetTypeID(number) == CFBooleanGetTypeID() }): .boolArray(numbers.map(\.boolValue))
                    case let numbers as [NSNumber] where numbers.contains(where: { number in CFNumberIsFloatType(number) }): .doubleArray(numbers.map(\.doubleValue))
                    case let numbers as [NSNumber]: .intArray(numbers.map(\.intValue))
                    default: nil
                    }
                return content.map { content in (AbsoluteConfigKey(ConfigKey(key)), ConfigValue(content, isSecret: false)) }
            }, uniquingKeysWith: { _, latest in latest })
    }
}
