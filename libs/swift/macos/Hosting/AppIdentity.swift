internal import CasePathsCore
public import Configuration
public import Foundation
internal import Logging
internal import OrderedCollections
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct AppIdentity: Sendable {
    public struct Configuration: Equatable, Sendable {
        public static let defaultOutputDirectoryKey: ConfigKey = "output.dir"
        public static let defaultStateDirectoryKey: ConfigKey = "state.dir"

        public var identifier: String
        public var version: String?
        public var build: String?
        public var environmentPrefix: String
        public var defaultLogsDirectory: URL
        public var defaultStateDirectory: URL
        public var outputDirectoryKey: ConfigKey
        public var stateDirectoryKey: ConfigKey

        public init(
            identifier: String, version: String? = nil, build: String? = nil, environmentPrefix: String? = nil, defaultLogsDirectory: URL? = nil, defaultStateDirectory: URL? = nil,
            outputDirectoryKey: ConfigKey = Self.defaultOutputDirectoryKey, stateDirectoryKey: ConfigKey = Self.defaultStateDirectoryKey
        ) {
            self.identifier = identifier
            self.version = version
            self.build = build
            self.environmentPrefix = environmentPrefix ?? identifier.split(separator: ".").last.map(String.init) ?? identifier
            self.defaultLogsDirectory = defaultLogsDirectory ?? .libraryDirectory.appending(components: "Logs", identifier, directoryHint: .isDirectory)
            self.defaultStateDirectory = defaultStateDirectory ?? .applicationSupportDirectory.appending(path: identifier, directoryHint: .isDirectory)
            self.outputDirectoryKey = outputDirectoryKey
            self.stateDirectoryKey = stateDirectoryKey
        }

        public static func bundle(_ bundle: Bundle = .main, process: ProcessInfo = .processInfo) -> Self {
            Self(
                identifier: bundle.bundleIdentifier ?? process.processName, version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                build: bundle.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String)
        }
    }

    final class UnrecognizedSettings: AccessReporter {
        private let raw: ConfigReader
        private let state = Mutex<(reports: OrderedDictionary<String, Logging.Logger.Metadata>, logged: Int, accepted: [AbsoluteConfigKey: [String]])>(([:], 0, [:]))

        fileprivate init(raw: ConfigReader) { self.raw = raw }

        func key(_ key: ConfigKey, accepting values: [String]) -> ConfigKey {
            state.withLock { state in state.accepted[AbsoluteConfigKey(key)] = values }
            return key
        }

        func report(_ event: AccessEvent) {
            let key = event.metadata.key
            state.withLock { state in
                let entry: (value: String, accepted: [String])? =
                    switch (event.providerResults.last?.result[case: \.failure], event.conversionError) {
                    case (let mismatch?, _): (raw.string(forKey: ConfigKey(key.components)) ?? String(describing: mismatch), [event.metadata.valueType.rawValue])
                    case (nil, let conversion?): (raw.string(forKey: ConfigKey(key.components)) ?? String(describing: conversion), state.accepted[key] ?? [event.metadata.valueType.rawValue])
                    case (nil, nil): nil
                    }
                state.reports[key.description] =
                    state.reports[key.description]
                    ?? entry.map { entry in ["variable": .string(key.description), "value": .string(entry.value), "accepted": .string(entry.accepted.joined(separator: ", "))] }
            }
        }

        func add(variable: String, value: String, accepted: [String]) {
            state.withLock { state in
                state.reports.merge([variable: ["variable": .string(variable), "value": .string(value), "accepted": .string(accepted.joined(separator: ", "))]]) { first, _ in first }
            }
        }

        func log(to logger: Logging.Logger) {
            state.withLock { state in state.reports.values.dropFirst(exchange(&state.logged, with: state.reports.count)) }.forEach { metadata in
                logger.warning("Setting value unrecognized, default stands", metadata: metadata)
            }
        }
    }

    public static let current = Self(configuration: .bundle())

    public let identifier: String
    public let version: String?
    public let build: String?
    public let logs: URL
    public let state: URL
    public let settings: ConfigReader
    let unrecognized: UnrecognizedSettings
    private let stored: MutableInMemoryProvider

    public init(configuration: Configuration) {
        self.init(configuration: configuration, preferences: UserDefaults.standard.configValues(of: configuration.identifier), environment: ProcessInfo.processInfo.environment)
    }

    package init(configuration: Configuration, preferences: [AbsoluteConfigKey: ConfigValue], environment: [String: String]) {
        let identifier = configuration.identifier
        let name = configuration.environmentPrefix
        let stored = MutableInMemoryProvider(name: identifier, initialValues: preferences)
        let providers: [any ConfigProvider] = [EnvironmentVariablesProvider(environmentVariables: environment).prefixKeys(with: [name]), stored]
        let unrecognized = UnrecognizedSettings(raw: ConfigReader(providers: providers))
        let settings = ConfigReader(providers: providers, accessReporter: unrecognized)
        self.identifier = identifier
        version = configuration.version
        build = configuration.build
        logs =
            settings.string(forKey: configuration.outputDirectoryKey).map { path in URL(filePath: path, directoryHint: .isDirectory).appending(components: name, "logs", directoryHint: .isDirectory) }
            ?? configuration.defaultLogsDirectory
        state = settings.string(forKey: configuration.stateDirectoryKey).map { path in URL(filePath: path, directoryHint: .isDirectory) } ?? configuration.defaultStateDirectory
        self.settings = settings
        self.unrecognized = unrecognized
        self.stored = stored
    }

    var preferences: [AbsoluteConfigKey: ConfigValue] { stored.withValues { $0 } }

    public func store(_ value: any Sendable?, forKey key: ConfigKey) {
        UserDefaults.standard.set(value, forKey: key.description)
        syncPreferences()
    }

    func syncPreferences() { stored.withValues { values in values = UserDefaults.standard.configValues(of: identifier) } }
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
