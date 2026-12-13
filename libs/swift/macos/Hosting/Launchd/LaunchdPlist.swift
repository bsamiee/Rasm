internal import Darwin
package import Encoding
package import Foundation
package import System
internal import launch

// --- [TYPES] ---------------------------------------------------------------------------

private protocol LaunchdDictionary: Codable {
    static var keys: [LaunchdKey<Self>] { get }

    init()
}

extension LaunchdDictionary {
    init(fields decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: StringCodingKey.self)
            return try Self.keys.reduce(into: Self()) { value, key in try key.decode(&value, fields) }
        }
    }

    func encode(fields encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            _ = try Self.keys.reduce(into: encoder.container(keyedBy: StringCodingKey.self)) { fields, key in try key.encode(self, &fields) }
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

private struct LaunchdKey<Root> {
    let decode: @Sendable (inout Root, KeyedDecodingContainer<StringCodingKey>) throws -> Void
    let encode: @Sendable (Root, inout KeyedEncodingContainer<StringCodingKey>) throws -> Void

    init<Value: Codable & SendableMetatype>(_ name: String, required path: any WritableKeyPath<Root, Value> & Sendable) {
        let key = StringCodingKey(stringValue: name)
        decode = { root, fields in root[keyPath: path] = try fields.decode(Value.self, forKey: key) }
        encode = { root, fields in try fields.encode(root[keyPath: path], forKey: key) }
    }

    init<Value, Decoded: Decodable & SendableMetatype, Encoded: Encodable & SendableMetatype>(
        _ name: String, _ path: any WritableKeyPath<Root, Value?> & Sendable, decoding: @escaping @Sendable (Decoded) -> Value?, encoding: @escaping @Sendable (Value) -> Encoded
    ) {
        let key = StringCodingKey(stringValue: name)
        decode = { root, fields in root[keyPath: path] = try fields.decodeIfPresent(Decoded.self, forKey: key).flatMap(decoding) }
        encode = { root, fields in try fields.encodeIfPresent(root[keyPath: path].map(encoding), forKey: key) }
    }

    init<Value: Codable & SendableMetatype>(_ name: String, _ path: any WritableKeyPath<Root, Value?> & Sendable) { self.init(name, path, decoding: \Value.self, encoding: \Value.self) }
}

package struct LaunchdPlist: Equatable, Sendable {
    // --- [TYPES]

    package enum SocketType: String, Codable, Sendable { case stream, dgram, seqpacket }

    package enum SocketFamily: String, Codable, Sendable { case ipv4 = "IPv4", ipv6 = "IPv6", ipv4v6 = "IPv4v6", unix = "Unix" }

    package enum SocketProtocol: String, Codable, Sendable { case tcp = "TCP", udp = "UDP" }

    package enum ProcessType: String, Codable, Sendable { case background = "Background", standard = "Standard", adaptive = "Adaptive", interactive = "Interactive" }

    package enum ExitTimeOut: RawRepresentable, Codable, Equatable, Sendable {
        case systemDefined
        case infinite
        case bounded(Duration)

        package init(rawValue seconds: Int64) {
            self =
                switch seconds {
                case ..<0: .systemDefined
                case 0: .infinite
                case let seconds: .bounded(.seconds(seconds))
                }
        }

        package var rawValue: Int64 {
            switch self {
            case .systemDefined: -1
            case .infinite: 0
            case .bounded(let duration): max(1, duration.components.seconds)
            }
        }
    }

    package enum KeepAlive: Codable, Equatable, Sendable {
        case always(Bool)
        case conditions(Conditions)

        package struct Conditions: Equatable, Sendable {
            package var successfulExit: Bool?
            package var crashed: Bool?
            package var networkState: Bool?
            package var afterInitialDemand: Bool?
            package var pathState: [String: Bool]?
            package var otherJobEnabled: [String: Bool]?

            package init() {}
        }

        package init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let value = try decoder.singleValueContainer()
                return try value.decodeIfMatching(Bool.self).map(Self.always) ?? .conditions(value.decode(Conditions.self))
            }
        }

        package func encode(to encoder: any Encoder) throws(EncodingError) {
            try EncodingError.converting(self, at: encoder.codingPath) {
                switch self {
                case .always(let flag): try flag.encode(to: encoder)
                case .conditions(let conditions): try conditions.encode(to: encoder)
                }
            }
        }
    }

    package struct CalendarInterval: Equatable, Sendable {
        package var minute: Int?
        package var hour: Int?
        package var day: Int?
        package var weekday: Int?
        package var month: Int?

        package init() {}
    }

    package struct Socket: Equatable, Sendable {
        package enum Service: Codable, Equatable, Sendable {
            case name(String)
            case port(Int)

            package init(from decoder: any Decoder) throws(DecodingError) {
                self = try DecodingError.converting(at: decoder.codingPath) {
                    let value = try decoder.singleValueContainer()
                    return try value.decodeIfMatching(String.self).map(Self.name) ?? .port(value.decode(Int.self))
                }
            }

            package func encode(to encoder: any Encoder) throws(EncodingError) {
                try EncodingError.converting(self, at: encoder.codingPath) {
                    switch self {
                    case .name(let name): try name.encode(to: encoder)
                    case .port(let port): try port.encode(to: encoder)
                    }
                }
            }
        }

        package var type: SocketType?
        package var passive: Bool?
        package var pathName: String?
        package var pathMode: Int?
        package var nodeName: String?
        package var serviceName: Service?
        package var family: SocketFamily?
        package var `protocol`: SocketProtocol?
        package var secureWithKey: String?

        package init() {}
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
    package var sockets: [String: [Socket]]?
    package var machServices: [String: JSONValue]?
    package var launchEvents: [String: [String: JSONValue]]?
    package var standardInPath: String?
    package var standardOutPath: String?
    package var standardErrorPath: String?
    package var processType: ProcessType?
    package var enableTransactions: Bool?
    package var enablePressuredExit: Bool?
    package var associatedBundleIdentifiers: [String]?

    package var enabledMachServices: Set<String> { Set((machServices ?? [:]).lazy.filter { _, value in value != .bool(false) }.map(\.key)) }

    package init(label: String) { self.label = label }
}

extension LaunchdPlist: LaunchdDictionary {
    fileprivate static let keys: [LaunchdKey<Self>] = [
        .init(LAUNCH_JOBKEY_LABEL, required: \.label), .init(LAUNCH_JOBKEY_DISABLED, \.disabled), .init(LAUNCH_JOBKEY_BUNDLEPROGRAM, \.bundleProgram), .init(LAUNCH_JOBKEY_PROGRAM, \.program),
        .init(LAUNCH_JOBKEY_PROGRAMARGUMENTS, \.programArguments), .init(LAUNCH_JOBKEY_WORKINGDIRECTORY, \.workingDirectory), .init(LAUNCH_JOBKEY_ENVIRONMENTVARIABLES, \.environmentVariables),
        .init(LAUNCH_JOBKEY_RUNATLOAD, \.runAtLoad), .init(LAUNCH_JOBKEY_KEEPALIVE, \.keepAlive), .init(LAUNCH_JOBKEY_EXITTIMEOUT, \.exitTimeOut),
        .init(LAUNCH_JOBKEY_THROTTLEINTERVAL, \.throttleInterval), .init(LAUNCH_JOBKEY_STARTINTERVAL, \.startInterval),
        .init(LAUNCH_JOBKEY_STARTCALENDARINTERVAL, \.startCalendarInterval, decoding: \OneOrMany<CalendarInterval>.elements, encoding: \.self), .init(LAUNCH_JOBKEY_WATCHPATHS, \.watchPaths),
        .init(LAUNCH_JOBKEY_QUEUEDIRECTORIES, \.queueDirectories),
        .init(LAUNCH_JOBKEY_SOCKETS, \.sockets, decoding: { (sockets: [String: OneOrMany<Socket>]) in sockets.mapValues(\.elements) }, encoding: \.self),
        .init(LAUNCH_JOBKEY_MACHSERVICES, \.machServices), .init(LAUNCH_JOBKEY_LAUNCHEVENTS, \.launchEvents), .init(LAUNCH_JOBKEY_STANDARDINPATH, \.standardInPath),
        .init(LAUNCH_JOBKEY_STANDARDOUTPATH, \.standardOutPath), .init(LAUNCH_JOBKEY_STANDARDERRORPATH, \.standardErrorPath), .init(LAUNCH_JOBKEY_PROCESSTYPE, \.processType),
        .init(LAUNCH_JOBKEY_ENABLETRANSACTIONS, \.enableTransactions), .init(LAUNCH_JOBKEY_ENABLEPRESSUREDEXIT, \.enablePressuredExit),
        .init(LAUNCH_JOBKEY_ASSOCIATEDBUNDLEIDENTIFIERS, \.associatedBundleIdentifiers, decoding: \OneOrMany<String>.elements, encoding: \.self)
    ]

    fileprivate init() { self.init(label: "") }

    package init(from decoder: any Decoder) throws(DecodingError) { try self.init(fields: decoder) }
    package func encode(to encoder: any Encoder) throws(EncodingError) { try encode(fields: encoder) }
}

extension LaunchdPlist.KeepAlive.Conditions: LaunchdDictionary {
    fileprivate static let keys: [LaunchdKey<Self>] = [
        .init(LAUNCH_JOBKEY_KEEPALIVE_SUCCESSFULEXIT, \.successfulExit), .init(LAUNCH_JOBKEY_KEEPALIVE_CRASHED, \.crashed), .init(LAUNCH_JOBKEY_KEEPALIVE_NETWORKSTATE, \.networkState),
        .init(LAUNCH_JOBKEY_KEEPALIVE_AFTERINITIALDEMAND, \.afterInitialDemand), .init(LAUNCH_JOBKEY_KEEPALIVE_PATHSTATE, \.pathState),
        .init(LAUNCH_JOBKEY_KEEPALIVE_OTHERJOBENABLED, \.otherJobEnabled)
    ]

    package init(from decoder: any Decoder) throws(DecodingError) { try self.init(fields: decoder) }
    package func encode(to encoder: any Encoder) throws(EncodingError) { try encode(fields: encoder) }
}

extension LaunchdPlist.CalendarInterval: LaunchdDictionary {
    fileprivate static let keys: [LaunchdKey<Self>] = [
        .init(LAUNCH_JOBKEY_CAL_MINUTE, \.minute), .init(LAUNCH_JOBKEY_CAL_HOUR, \.hour), .init(LAUNCH_JOBKEY_CAL_DAY, \.day), .init(LAUNCH_JOBKEY_CAL_WEEKDAY, \.weekday),
        .init(LAUNCH_JOBKEY_CAL_MONTH, \.month)
    ]

    package init(from decoder: any Decoder) throws(DecodingError) { try self.init(fields: decoder) }
    package func encode(to encoder: any Encoder) throws(EncodingError) { try encode(fields: encoder) }
}

extension LaunchdPlist.Socket: LaunchdDictionary {
    fileprivate static let keys: [LaunchdKey<Self>] = [
        .init(LAUNCH_JOBSOCKETKEY_TYPE, \.type), .init(LAUNCH_JOBSOCKETKEY_PASSIVE, \.passive), .init(LAUNCH_JOBSOCKETKEY_PATHNAME, \.pathName), .init(LAUNCH_JOBSOCKETKEY_PATHMODE, \.pathMode),
        .init(LAUNCH_JOBSOCKETKEY_NODENAME, \.nodeName), .init(LAUNCH_JOBSOCKETKEY_SERVICENAME, \.serviceName), .init(LAUNCH_JOBSOCKETKEY_FAMILY, \.family),
        .init(LAUNCH_JOBSOCKETKEY_PROTOCOL, \.protocol), .init(LAUNCH_JOBSOCKETKEY_SECUREWITHKEY, \.secureWithKey)
    ]

    package init(from decoder: any Decoder) throws(DecodingError) { try self.init(fields: decoder) }
    package func encode(to encoder: any Encoder) throws(EncodingError) { try encode(fields: encoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchdPlist {
    package init(data: Data) throws(HostingError) {
        self = try HostingError.catching { try PropertyListDecoder().decode(Self.self, from: data) }
    }

    package init(contentsOf url: URL) throws(HostingError) {
        self = try HostingError.catching(at: url) { try Self(data: Data(contentsOf: url)) }
    }

    package func encodePropertyList() throws(HostingError) -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        return try HostingError.catching { try encoder.encode(self) }
    }

    package func resolveExecutable(
        in bundle: URL? = nil, isExecutable: (FilePath) -> Bool = { candidate in unsafe candidate.withPlatformString { path in unsafe access(path, X_OK) == 0 } }
    ) -> FilePath? {
        let stated = (bundleProgram ?? program ?? programArguments?.first).map { FilePath($0) }.flatMap { path in path.isEmpty ? nil : path }
        return switch (bundleProgram, program, stated) {
        case (_, _, nil): nil
        case (.some, _, let path?) where path.isRelative:
            bundle.flatMap { bundle in
                let root = FilePath(bundle.path(percentEncoded: false)).lexicallyNormalized()
                return root.lexicallyResolving(path).flatMap { candidate in candidate == root ? nil : candidate }
            }
        case (.some, _, _): nil
        case (nil, _, let path?) where path.isAbsolute: path
        case (nil, .some, _): nil
        case (nil, nil, let path?): _PATH_STDPATH.split(separator: ":").lazy.map { directory in FilePath(String(directory)).appending(path.components) }.first(where: isExecutable)
        }
    }
}
