internal import Algorithms
internal import CasePathsCore
internal import Concurrency
public import Configuration
internal import Encoding
public import Foundation
internal import Logging
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct AppIdentity: Sendable {
    public struct Configuration: Equatable, Sendable {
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
            outputDirectoryKey: ConfigKey = "output.dir", stateDirectoryKey: ConfigKey = "state.dir"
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
        private enum Reading: Hashable {
            case lookup(AbsoluteConfigKey)
            case entries(AbsoluteConfigKey)
        }

        private let state = Mutex<(accepted: [AbsoluteConfigKey: [String]], standing: [Reading: [Logging.Logger.Metadata]], pending: [Logging.Logger.Metadata])>(([:], [:], []))

        func key(_ key: ConfigKey, accepting values: [String]) -> ConfigKey {
            state.withLock { held in held.accepted[AbsoluteConfigKey(key)] = values }
            return key
        }

        func report(_ event: AccessEvent) {
            let key = event.metadata.key
            let supplier = event.providerResults.last
            let rejected: String? =
                switch supplier?.result {
                case .failure(let failure)?: String(describing: failure)
                case .success(let lookup)?: event.conversionError.flatMap { _ in lookup.value?.description }
                case nil: nil
                }
            let accepted = state.withLock { held in held.accepted[key] } ?? [event.metadata.valueType.rawValue]
            replace(.lookup(key), of: key, with: [rejected].compactMap(\.self), accepting: accepted, provider: supplier?.providerName)
        }

        func parsed(_ key: ConfigKey, rejected entries: [String], accepting accepted: [String]) {
            let key = AbsoluteConfigKey(key)
            replace(.entries(key), of: key, with: Array(entries.uniqued()), accepting: accepted)
        }

        func log(to logger: Logging.Logger) {
            let pending = state.withLock { held in exchange(&held.pending, with: []) }
            pending.forEach { rejection in logger.warning("Setting value unrecognized, default stands", metadata: rejection) }
        }

        private func replace(_ reading: Reading, of key: AbsoluteConfigKey, with values: [String], accepting accepted: [String], provider: String? = nil) {
            let fields: [String: String?] = ["variable": key.description, "accepted": accepted.joined(separator: ", "), "provider": provider]
            let shared: Logging.Logger.Metadata = fields.compactMapValues { text in text.map(Logging.Logger.MetadataValue.string) }
            let rejections = values.map { value in shared.merging(["value": .string(value)]) { _, value in value } }
            state.withLock { held in
                let standing = held.standing.updateValue(rejections, forKey: reading) ?? []
                held.pending += rejections.filter { rejection in !standing.contains(rejection) }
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
    let changes = Broadcast<Void>()
    private let stored: MutableInMemoryProvider

    public init(configuration: Configuration) {
        self.init(configuration: configuration, preferences: UserDefaults.standard.configValues(of: configuration.identifier), environment: ProcessInfo.processInfo.environment)
    }

    init(configuration: Configuration, preferences: [AbsoluteConfigKey: ConfigValue], environment: [String: String]) {
        let identifier = configuration.identifier
        let name = configuration.environmentPrefix
        let stored = MutableInMemoryProvider(name: identifier, initialValues: preferences)
        let providers: [any ConfigProvider] = [EnvironmentVariablesProvider(environmentVariables: environment).prefixKeys(with: [name]), stored]
        let unrecognized = UnrecognizedSettings()
        let settings = ConfigReader(providers: providers, accessReporter: unrecognized)
        self.identifier = identifier
        version = configuration.version
        build = configuration.build
        func directory(_ key: ConfigKey) -> URL? { settings.string(forKey: key).flatMap { path in path.isEmpty ? nil : URL(filePath: path, directoryHint: .isDirectory) } }
        logs = directory(configuration.outputDirectoryKey)?.appending(components: name, "logs", directoryHint: .isDirectory) ?? configuration.defaultLogsDirectory
        state = directory(configuration.stateDirectoryKey) ?? configuration.defaultStateDirectory
        self.settings = settings
        self.unrecognized = unrecognized
        self.stored = stored
    }

    var preferences: [AbsoluteConfigKey: ConfigValue] { stored.withValues { $0 } }

    public func store(_ value: any Sendable?, forKey key: ConfigKey) throws(HostingError) {
        try HostingError.require(identifier != UserDefaults.globalDomain, .unavailablePreferences(identifier))
        let defaults = try HostingError.require(identifier == Configuration.bundle().identifier ? UserDefaults.standard : UserDefaults(suiteName: identifier), or: .unavailablePreferences(identifier))
        try HostingError.require(value.map { value in CFPropertyListIsValid(value as AnyObject, .binaryFormat_v1_0) } ?? true, .source(CocoaError(.propertyListWriteInvalid)))
        defaults.set(value, forKey: key.description)
        syncPreferences(from: defaults)
        changes.yield(())
    }

    func syncPreferences(from defaults: UserDefaults = .standard) { stored.withValues { $0 = defaults.configValues(of: identifier) } }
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
                    case let number as NSNumber where JSONValue(number).is(\.bool): .bool(number.boolValue)
                    case let number as NSNumber where JSONValue(number).is(\.number): .double(number.doubleValue)
                    case let number as NSNumber: .int(number.intValue)
                    case let numbers as [NSNumber] where numbers.allSatisfy({ number in JSONValue(number).is(\.bool) }): .boolArray(numbers.map(\.boolValue))
                    case let numbers as [NSNumber] where numbers.contains(where: { number in JSONValue(number).is(\.number) }): .doubleArray(numbers.map(\.doubleValue))
                    case let numbers as [NSNumber]: .intArray(numbers.map(\.intValue))
                    default: nil
                    }
                return content.map { content in (AbsoluteConfigKey(ConfigKey(key)), ConfigValue(content, isSecret: false)) }
            }, uniquingKeysWith: { _, latest in latest })
    }
}
