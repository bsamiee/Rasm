import CasePathsCore
package import Configuration
package import Foundation
package import Logging
import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct AppIdentity: Sendable {
    package final class UnrecognizedSettings: AccessReporter {
        private let raw: ConfigReader
        private let state = Mutex<(reported: Set<String>, pending: [Logging.Logger.Metadata], accepted: [AbsoluteConfigKey: [String]])>(([], [], [:]))

        package init(raw: ConfigReader) { self.raw = raw }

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
    package let stored: MutableInMemoryProvider
    package let unrecognized: UnrecognizedSettings
    private let isMainBundle: Bool

    package var preferences: [AbsoluteConfigKey: ConfigValue] {
        Self.preferences(for: identifier)
    }

    package init(bundle: Bundle = .main) {
        let identifier: String = bundle.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let segments: [Substring] = identifier.split(separator: ".")
        let name: String = segments.last.map(String.init) ?? identifier
        let stored = MutableInMemoryProvider(name: identifier, initialValues: Self.preferences(for: identifier))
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
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        build = bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        self.logs = logs
        self.state = state
        self.settings = settings
        self.stored = stored
        self.unrecognized = unrecognized
        isMainBundle = bundle == .main
    }

    package func store(_ value: any Sendable?, forKey key: ConfigKey) {
        let defaults = isMainBundle ? UserDefaults.standard : (UserDefaults(suiteName: identifier) ?? .standard)
        defaults.set(value, forKey: key.description)
        stored.setValue(value.flatMap(Self.configValue(from:)), forKey: AbsoluteConfigKey(key))
    }

    package func syncPreferences(previous keys: Set<AbsoluteConfigKey>) -> Set<AbsoluteConfigKey> {
        let next = preferences
        stored.setValues(keys.subtracting(next.keys).reduce(into: next.mapValues(Optional.some)) { values, removed in values[removed] = .some(nil) })
        return Set(next.keys)
    }

    private static func preferences(for identifier: String) -> [AbsoluteConfigKey: ConfigValue] {
        (UserDefaults.standard.persistentDomain(forName: identifier) ?? [:]).reduce(into: [:]) { values, entry in
            values[AbsoluteConfigKey(ConfigKey(entry.key))] = Self.configValue(from: entry.value)
        }
    }

    private static func configValue(from value: Any) -> ConfigValue? {
        let content: ConfigContent
        switch value {
            case let text as String: content = .string(text)
            case let texts as [String]: content = .stringArray(texts)
            case let data as Data: content = .bytes(Array(data))
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): content = .bool(number.boolValue)
            case let number as NSNumber where CFNumberIsFloatType(number): content = .double(number.doubleValue)
            case let number as NSNumber: content = .int(number.intValue)
            default: return nil
        }
        return ConfigValue(content, isSecret: false)
    }
}
