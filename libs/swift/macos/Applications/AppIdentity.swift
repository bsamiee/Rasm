internal import CasePathsCore
package import Configuration
package import Foundation
package import Logging
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct AppIdentity: Sendable {
    package final class UnrecognizedSettings: AccessReporter {
        private let raw: ConfigReader
        private let state = Mutex<(reported: Set<String>, pending: [Logging.Logger.Metadata], accepted: [AbsoluteConfigKey: [String]])>(([], [], [:]))

        fileprivate init(raw: ConfigReader) { self.raw = raw }

        package func key(_ key: ConfigKey, accepting values: [String]) -> ConfigKey {
            state.withLock { state in state.accepted[AbsoluteConfigKey(key)] = values }
            return key
        }

        package func report(_ event: AccessEvent) {
            let (key, mismatch) = (event.metadata.key, event.providerResults.last?.result[case: \.failure])
            guard let failure = mismatch ?? event.conversionError else { return }
            let rule = mismatch == nil ? state.withLock { state in state.accepted[key] } : nil
            add(variable: key.description, value: raw.string(forKey: ConfigKey(key.components)) ?? String(describing: failure), accepted: rule ?? [event.metadata.valueType.rawValue])
        }

        package func add(variable: String, value: String, accepted: [String]) {
            state.withLock { state in
                if state.reported.insert(variable).inserted {
                    state.pending.append(["variable": .string(variable), "value": .string(value), "accepted": .string(accepted.joined(separator: ", "))])
                }
            }
        }

        package func log(to logger: Logging.Logger) {
            for metadata in state.withLock({ state in exchange(&state.pending, with: []) }) {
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
    private let usesCustomDomain: Bool

    package var preferences: [AbsoluteConfigKey: ConfigValue] {
        Self.preferences(for: identifier, defaults: userDefaults())
    }

    private init() {
        let bundle = Bundle.main
        let usesCustomDomain = bundle.bundleIdentifier == nil
        let identifier: String = bundle.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let defaults: UserDefaults = usesCustomDomain ? (UserDefaults(suiteName: identifier) ?? .standard) : .standard
        let segments: [Substring] = identifier.split(separator: ".")
        let name: String = segments.last.map(String.init) ?? identifier
        let stored = MutableInMemoryProvider(name: identifier, initialValues: Self.preferences(for: identifier, defaults: defaults))
        let providers: [any ConfigProvider] = [EnvironmentVariablesProvider().prefixKeys(with: ConfigKey([name])), stored]
        let unrecognized = UnrecognizedSettings(raw: ConfigReader(providers: providers))
        let settings = ConfigReader(providers: providers, accessReporter: unrecognized)
        let logs: URL =
            settings.string(forKey: "output.dir").map { path in URL(filePath: path, directoryHint: .isDirectory).appending(components: name, "logs", directoryHint: .isDirectory) }
            ?? URL.libraryDirectory.appending(components: "Logs", identifier, directoryHint: .isDirectory)
        let state: URL =
            settings.string(forKey: "state.dir").map { path in URL(filePath: path, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: identifier, directoryHint: .isDirectory)
        self.identifier = identifier
        self.usesCustomDomain = usesCustomDomain
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        build = bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        self.logs = logs
        self.state = state
        self.settings = settings
        self.stored = stored
        self.unrecognized = unrecognized
    }

    package func store(_ value: any Sendable?, forKey key: ConfigKey) {
        userDefaults().set(value, forKey: key.description)
        stored.setValue(value.flatMap(Self.configValue(from:)), forKey: AbsoluteConfigKey(key))
    }

    package func syncPreferences(previous keys: Set<AbsoluteConfigKey>) -> Set<AbsoluteConfigKey> {
        let next = preferences
        let removed: [AbsoluteConfigKey: ConfigValue?] = Dictionary(uniqueKeysWithValues: keys.subtracting(next.keys).map { key in (key, nil) })
        stored.setValues(next.mapValues(Optional.some).merging(removed) { _, removed in removed })
        return Set(next.keys)
    }

    private func userDefaults() -> UserDefaults {
        usesCustomDomain ? (UserDefaults(suiteName: identifier) ?? .standard) : .standard
    }

    private static func preferences(for identifier: String, defaults: UserDefaults) -> [AbsoluteConfigKey: ConfigValue] {
        let domain = defaults.persistentDomain(forName: identifier) ?? [:]
        return Dictionary(
            domain.compactMap { key, value in Self.configValue(from: value).map { config in (AbsoluteConfigKey(ConfigKey(key)), config) } },
            uniquingKeysWith: { _, latest in latest },
        )
    }

    private static func configValue(from value: Any) -> ConfigValue? {
        let content: ConfigContent? =
            switch value {
                case let text as String: .string(text)
                case let texts as [String]: .stringArray(texts)
                case let data as Data: .bytes(Array(data))
                case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): .bool(number.boolValue)
                case let number as NSNumber where CFNumberIsFloatType(number): .double(number.doubleValue)
                case let number as NSNumber: .int(number.intValue)
                default: nil
            }
        return content.map { content in ConfigValue(content, isSecret: false) }
    }
}
