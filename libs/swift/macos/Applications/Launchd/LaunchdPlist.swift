package import CasePaths
internal import Darwin
package import Encoding
package import Errors
package import Foundation
package import System
internal import launch

// --- [MODELS] --------------------------------------------------------------------------

package struct LaunchdPlist: Codable, Equatable, Sendable {
    // --- [TYPES]

    package enum SocketType: String, Codable, Equatable, Hashable, Sendable {
        case stream
        case dgram
        case seqpacket
    }

    package enum SocketFamily: String, Codable, Equatable, Hashable, Sendable {
        case ipv4 = "IPv4"
        case ipv6 = "IPv6"
        case ipv4v6 = "IPv4v6"
        case unix = "Unix"
    }

    package enum SocketProtocol: String, Codable, Equatable, Hashable, Sendable {
        case tcp = "TCP"
        case udp = "UDP"
    }

    package enum ProcessType: String, Codable, Equatable, Hashable, Sendable {
        case background = "Background"
        case standard = "Standard"
        case adaptive = "Adaptive"
        case interactive = "Interactive"
    }

    @CasePathable
    package enum ExitTimeOut: Codable, Equatable, Sendable {
        case systemDefined
        case infinite
        case bounded(Duration)

        package init(from decoder: any Decoder) throws {
            let seconds: Int = try decoder.singleValueContainer().decode(Int.self)
            self =
                switch seconds {
                    case 1...: .bounded(.seconds(seconds))
                    case 0: .infinite
                    default: .systemDefined
                }
        }

        package func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
                case .systemDefined: try container.encode(-1)
                case .infinite: try container.encode(0)
                case .bounded(let duration): try container.encode(max(1, Int(duration.components.seconds)))
            }
        }
    }

    package enum KeepAlive: Codable, Equatable, Sendable {
        case always(Bool)
        case conditions(Conditions)

        package struct Conditions: Codable, Equatable, Sendable {
            private enum CodingKeys: String, CodingKey {
                case successfulExit = "SuccessfulExit"
                case crashed = "Crashed"
                case networkState = "NetworkState"
                case afterInitialDemand = "AfterInitialDemand"
                case pathState = "PathState"
                case otherJobEnabled = "OtherJobEnabled"
            }

            package var successfulExit: Bool?
            package var crashed: Bool?
            package var networkState: Bool?
            package var afterInitialDemand: Bool?
            package var pathState: [String: Bool]?
            package var otherJobEnabled: [String: Bool]?

            package init(
                successfulExit: Bool? = nil,
                crashed: Bool? = nil,
                networkState: Bool? = nil,
                afterInitialDemand: Bool? = nil,
                pathState: [String: Bool]? = nil,
                otherJobEnabled: [String: Bool]? = nil,
            ) {
                self.successfulExit = successfulExit
                self.crashed = crashed
                self.networkState = networkState
                self.afterInitialDemand = afterInitialDemand
                self.pathState = pathState
                self.otherJobEnabled = otherJobEnabled
            }
        }

        package init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            self = try container.decodeIfMatching(Bool.self).map(Self.always) ?? .conditions(try container.decode(Conditions.self))
        }

        package func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
                case .always(let flag): try container.encode(flag)
                case .conditions(let conditions): try container.encode(conditions)
            }
        }
    }

    package struct CalendarInterval: Codable, Equatable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case minute = "Minute"
            case hour = "Hour"
            case day = "Day"
            case weekday = "Weekday"
            case month = "Month"
        }

        package var minute: Int?
        package var hour: Int?
        package var day: Int?
        package var weekday: Int?
        package var month: Int?

        package init(minute: Int? = nil, hour: Int? = nil, day: Int? = nil, weekday: Int? = nil, month: Int? = nil) {
            (self.minute, self.hour, self.day, self.weekday, self.month) = (minute, hour, day, weekday, month)
        }
    }

    package struct Socket: Codable, Equatable, Sendable {
        private enum Service: Codable, Equatable, Sendable {
            case name(String)
            case port(Int)

            var stringValue: String {
                switch self {
                    case .name(let name): name
                    case .port(let port): String(port)
                }
            }

            init(from decoder: any Decoder) throws {
                let value = try decoder.singleValueContainer()
                self = try value.decodeIfMatching(String.self).map(Self.name) ?? .port(value.decode(Int.self))
            }

            func encode(to encoder: any Encoder) throws {
                var value = encoder.singleValueContainer()
                switch self {
                    case .name(let name): try value.encode(name)
                    case .port(let port): try value.encode(port)
                }
            }
        }

        private enum CodingKeys: CaseIterable, CodingKey {
            case type, passive, pathName, pathMode, nodeName, service, family, `protocol`, secureWithKey

            private static let named: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { key in (key.stringValue, key) })

            init?(stringValue: String) {
                guard let key = Self.named[stringValue] else { return nil }
                self = key
            }

            var stringValue: String {
                switch self {
                    case .type: LAUNCH_JOBSOCKETKEY_TYPE
                    case .passive: LAUNCH_JOBSOCKETKEY_PASSIVE
                    case .pathName: LAUNCH_JOBSOCKETKEY_PATHNAME
                    case .pathMode: LAUNCH_JOBSOCKETKEY_PATHMODE
                    case .nodeName: LAUNCH_JOBSOCKETKEY_NODENAME
                    case .service: LAUNCH_JOBSOCKETKEY_SERVICENAME
                    case .family: LAUNCH_JOBSOCKETKEY_FAMILY
                    case .protocol: LAUNCH_JOBSOCKETKEY_PROTOCOL
                    case .secureWithKey: LAUNCH_JOBSOCKETKEY_SECUREWITHKEY
                }
            }
        }

        package var type: SocketType?
        package var passive: Bool?
        package var pathName: String?
        package var pathMode: Int?
        package var nodeName: String?
        private var service: Service?
        package var family: SocketFamily?
        package var `protocol`: SocketProtocol?
        package var secureWithKey: String?

        package var serviceName: String? {
            get { service?.stringValue }
            set { service = newValue.map(Service.name) }
        }

        package init(
            type: SocketType? = nil,
            passive: Bool? = nil,
            pathName: String? = nil,
            pathMode: Int? = nil,
            nodeName: String? = nil,
            serviceName: String? = nil,
            family: SocketFamily? = nil,
            protocol: SocketProtocol? = nil,
            secureWithKey: String? = nil,
        ) {
            self.type = type
            self.passive = passive
            self.pathName = pathName
            self.pathMode = pathMode
            self.nodeName = nodeName
            service = serviceName.map(Service.name)
            self.family = family
            self.protocol = `protocol`
            self.secureWithKey = secureWithKey
        }
    }

    private struct EnabledEntry: Decodable, Equatable, Sendable {
        let isEnabled: Bool

        init(from decoder: any Decoder) throws {
            isEnabled = try decoder.singleValueContainer().decodeIfMatching(Bool.self) ?? true
        }
    }

    private enum CodingKeys: CaseIterable, CodingKey {
        case label
        case disabled
        case bundleProgram
        case program
        case programArguments
        case workingDirectory
        case environmentVariables
        case runAtLoad
        case keepAlive
        case exitTimeOut
        case throttleInterval
        case startInterval
        case startCalendarInterval
        case watchPaths
        case queueDirectories
        case sockets
        case machServices
        case launchEvents
        case standardInPath
        case standardOutPath
        case standardErrorPath
        case processType
        case enableTransactions
        case enablePressuredExit
        case associatedBundleIdentifiers

        private static let named: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { key in (key.stringValue, key) })

        init?(stringValue: String) {
            guard let key = Self.named[stringValue] else { return nil }
            self = key
        }

        var stringValue: String {
            switch self {
                case .label: LAUNCH_JOBKEY_LABEL
                case .disabled: LAUNCH_JOBKEY_DISABLED
                case .bundleProgram: LAUNCH_JOBKEY_BUNDLEPROGRAM
                case .program: LAUNCH_JOBKEY_PROGRAM
                case .programArguments: LAUNCH_JOBKEY_PROGRAMARGUMENTS
                case .workingDirectory: LAUNCH_JOBKEY_WORKINGDIRECTORY
                case .environmentVariables: LAUNCH_JOBKEY_ENVIRONMENTVARIABLES
                case .runAtLoad: LAUNCH_JOBKEY_RUNATLOAD
                case .keepAlive: LAUNCH_JOBKEY_KEEPALIVE
                case .exitTimeOut: LAUNCH_JOBKEY_EXITTIMEOUT
                case .throttleInterval: LAUNCH_JOBKEY_THROTTLEINTERVAL
                case .startInterval: LAUNCH_JOBKEY_STARTINTERVAL
                case .startCalendarInterval: LAUNCH_JOBKEY_STARTCALENDARINTERVAL
                case .watchPaths: LAUNCH_JOBKEY_WATCHPATHS
                case .queueDirectories: LAUNCH_JOBKEY_QUEUEDIRECTORIES
                case .sockets: LAUNCH_JOBKEY_SOCKETS
                case .machServices: LAUNCH_JOBKEY_MACHSERVICES
                case .launchEvents: LAUNCH_JOBKEY_LAUNCHEVENTS
                case .standardInPath: LAUNCH_JOBKEY_STANDARDINPATH
                case .standardOutPath: LAUNCH_JOBKEY_STANDARDOUTPATH
                case .standardErrorPath: LAUNCH_JOBKEY_STANDARDERRORPATH
                case .processType: LAUNCH_JOBKEY_PROCESSTYPE
                case .enableTransactions: LAUNCH_JOBKEY_ENABLETRANSACTIONS
                case .enablePressuredExit: LAUNCH_JOBKEY_ENABLEPRESSUREDEXIT
                case .associatedBundleIdentifiers: LAUNCH_JOBKEY_ASSOCIATEDBUNDLEIDENTIFIERS
            }
        }
    }

    // --- [STATE]

    package var label: String
    package var disabled: Bool?
    package var bundleProgram: String?
    package var program: String?
    package var programArguments: [String]?
    package var workingDirectory: String?
    package var environmentVariables: [String: String]?
    package var runAtLoad: Bool?
    package var keepAlive: KeepAlive?
    package var exitTimeOut: ExitTimeOut?
    package var throttleInterval: Int?
    package var startInterval: Int?
    package var startCalendarInterval: [CalendarInterval]?
    package var watchPaths: [String]?
    package var queueDirectories: [String]?
    package var sockets: [String: Socket]?
    package var machServices: Set<String>
    package var launchEvents: [String: [String: JSONValue]]
    package var standardInPath: String?
    package var standardOutPath: String?
    package var standardErrorPath: String?
    package var processType: ProcessType?
    package var enableTransactions: Bool?
    package var enablePressuredExit: Bool?
    package var associatedBundleIdentifiers: [String]?

    package init(
        label: String,
        disabled: Bool? = nil,
        bundleProgram: String? = nil,
        program: String? = nil,
        programArguments: [String]? = nil,
        workingDirectory: String? = nil,
        environmentVariables: [String: String]? = nil,
        runAtLoad: Bool? = nil,
        keepAlive: KeepAlive? = nil,
        exitTimeOut: ExitTimeOut? = nil,
        throttleInterval: Int? = nil,
        startInterval: Int? = nil,
        startCalendarInterval: [CalendarInterval]? = nil,
        watchPaths: [String]? = nil,
        queueDirectories: [String]? = nil,
        sockets: [String: Socket]? = nil,
        machServices: Set<String> = [],
        launchEvents: [String: [String: JSONValue]] = [:],
        standardInPath: String? = nil,
        standardOutPath: String? = nil,
        standardErrorPath: String? = nil,
        processType: ProcessType? = nil,
        enableTransactions: Bool? = nil,
        enablePressuredExit: Bool? = nil,
        associatedBundleIdentifiers: [String]? = nil,
    ) {
        self.label = label
        self.disabled = disabled
        self.bundleProgram = bundleProgram
        self.program = program
        self.programArguments = programArguments
        self.workingDirectory = workingDirectory
        self.environmentVariables = environmentVariables
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.exitTimeOut = exitTimeOut
        self.throttleInterval = throttleInterval
        self.startInterval = startInterval
        self.startCalendarInterval = startCalendarInterval
        self.watchPaths = watchPaths
        self.queueDirectories = queueDirectories
        self.sockets = sockets
        self.machServices = machServices
        self.launchEvents = launchEvents
        self.standardInPath = standardInPath
        self.standardOutPath = standardOutPath
        self.standardErrorPath = standardErrorPath
        self.processType = processType
        self.enableTransactions = enableTransactions
        self.enablePressuredExit = enablePressuredExit
        self.associatedBundleIdentifiers = associatedBundleIdentifiers
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        label = try fields.decode(String.self, forKey: .label)
        disabled = try fields.decodeIfPresent(Bool.self, forKey: .disabled)
        bundleProgram = try fields.decodeIfPresent(String.self, forKey: .bundleProgram)
        program = try fields.decodeIfPresent(String.self, forKey: .program)
        programArguments = try fields.decodeIfPresent([String].self, forKey: .programArguments)
        workingDirectory = try fields.decodeIfPresent(String.self, forKey: .workingDirectory)
        environmentVariables = try fields.decodeIfPresent([String: String].self, forKey: .environmentVariables)
        runAtLoad = try fields.decodeIfPresent(Bool.self, forKey: .runAtLoad)
        keepAlive = try fields.decodeIfPresent(KeepAlive.self, forKey: .keepAlive)
        exitTimeOut = try fields.decodeIfPresent(ExitTimeOut.self, forKey: .exitTimeOut)
        throttleInterval = try fields.decodeIfPresent(Int.self, forKey: .throttleInterval)
        startInterval = try fields.decodeIfPresent(Int.self, forKey: .startInterval)
        startCalendarInterval = try Self.decodeOneOrMany(CalendarInterval.self, from: fields, forKey: .startCalendarInterval)
        watchPaths = try fields.decodeIfPresent([String].self, forKey: .watchPaths)
        queueDirectories = try fields.decodeIfPresent([String].self, forKey: .queueDirectories)
        sockets = try fields.decodeIfPresent([String: Socket].self, forKey: .sockets)
        machServices = Set((try fields.decodeIfPresent([String: EnabledEntry].self, forKey: .machServices) ?? [:]).filter(\.value.isEnabled).keys)
        launchEvents = try fields.decodeIfPresent([String: [String: JSONValue]].self, forKey: .launchEvents) ?? [:]
        standardInPath = try fields.decodeIfPresent(String.self, forKey: .standardInPath)
        standardOutPath = try fields.decodeIfPresent(String.self, forKey: .standardOutPath)
        standardErrorPath = try fields.decodeIfPresent(String.self, forKey: .standardErrorPath)
        processType = try fields.decodeIfPresent(ProcessType.self, forKey: .processType)
        enableTransactions = try fields.decodeIfPresent(Bool.self, forKey: .enableTransactions)
        enablePressuredExit = try fields.decodeIfPresent(Bool.self, forKey: .enablePressuredExit)
        associatedBundleIdentifiers = try Self.decodeOneOrMany(String.self, from: fields, forKey: .associatedBundleIdentifiers)
    }

    private static func decodeOneOrMany<Element: Decodable>(
        _: Element.Type,
        from fields: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
    ) throws -> [Element]? {
        guard fields.contains(key), try !fields.decodeNil(forKey: key) else { return nil }
        do {
            return try fields.decode([Element].self, forKey: key)
        } catch DecodingError.typeMismatch(_, let context) where context.codingPath.count == fields.codingPath.count + 1 {
            return [try fields.decode(Element.self, forKey: key)]
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(label, forKey: .label)
        try fields.encodeIfPresent(disabled, forKey: .disabled)
        try fields.encodeIfPresent(bundleProgram, forKey: .bundleProgram)
        try fields.encodeIfPresent(program, forKey: .program)
        try fields.encodeIfPresent(programArguments, forKey: .programArguments)
        try fields.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        try fields.encodeIfPresent(environmentVariables, forKey: .environmentVariables)
        try fields.encodeIfPresent(runAtLoad, forKey: .runAtLoad)
        try fields.encodeIfPresent(keepAlive, forKey: .keepAlive)
        try fields.encodeIfPresent(exitTimeOut, forKey: .exitTimeOut)
        try fields.encodeIfPresent(throttleInterval, forKey: .throttleInterval)
        try fields.encodeIfPresent(startInterval, forKey: .startInterval)
        try fields.encodeIfPresent(startCalendarInterval, forKey: .startCalendarInterval)
        try fields.encodeIfPresent(watchPaths, forKey: .watchPaths)
        try fields.encodeIfPresent(queueDirectories, forKey: .queueDirectories)
        try fields.encodeIfPresent(sockets, forKey: .sockets)
        if !machServices.isEmpty { try fields.encode(Dictionary(uniqueKeysWithValues: machServices.map { name in (name, true) }), forKey: .machServices) }
        if !launchEvents.isEmpty { try fields.encode(launchEvents, forKey: .launchEvents) }
        try fields.encodeIfPresent(standardInPath, forKey: .standardInPath)
        try fields.encodeIfPresent(standardOutPath, forKey: .standardOutPath)
        try fields.encodeIfPresent(standardErrorPath, forKey: .standardErrorPath)
        try fields.encodeIfPresent(processType, forKey: .processType)
        try fields.encodeIfPresent(enableTransactions, forKey: .enableTransactions)
        try fields.encodeIfPresent(enablePressuredExit, forKey: .enablePressuredExit)
        try fields.encodeIfPresent(associatedBundleIdentifiers, forKey: .associatedBundleIdentifiers)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchdPlist {
    package init(data: Data, subject: String = "launchd plist") throws(DomainError<ApplicationReason>) {
        do {
            self = try PropertyListDecoder().decode(Self.self, from: data)
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }

    package init(contentsOf url: URL) throws(DomainError<ApplicationReason>) {
        let path = url.path(percentEncoded: false)
        let data = try Self.readData(at: url, subject: path)
        try self.init(data: data, subject: path)
    }

    package func encodePropertyList() throws(DomainError<ApplicationReason>) -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        do {
            return try encoder.encode(self)
        } catch {
            throw DomainError<ApplicationReason>(subject: label, reason: .foundation(error as NSError))
        }
    }

    package func resolveExecutable(
        in bundle: URL? = nil,
        isExecutable: (FilePath) -> Bool = { candidate in
            unsafe candidate.withPlatformString { path in unsafe access(path, X_OK) == 0 }
        },
    ) -> FilePath? {
        if let relative = bundleProgram {
            guard !relative.isEmpty else { return nil }
            return bundle.map { bundle in FilePath(bundle.path(percentEncoded: false)).appending(relative) }
        }
        guard let target = program ?? programArguments?.first, !target.isEmpty else { return nil }
        let path = FilePath(target)
        if path.isAbsolute { return path }
        if let component = FilePath.Component(target), component.kind == .regular {
            return _PATH_STDPATH.split(separator: ":").lazy
                .map { directory in FilePath(String(directory)).appending(component) }
                .first(where: isExecutable)
        }
        return FilePath("/").pushing(FilePath(workingDirectory ?? "/")).pushing(path)
    }

    private static func readData(at url: URL, subject: String) throws(DomainError<ApplicationReason>) -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }
}
