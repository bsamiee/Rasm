internal import AsyncAlgorithms
internal import CasePaths
public import Encoding
public import Files
public import Foundation
public import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

public struct MappingDocument: Sendable {
    public enum Format: String, Codable, Sendable {
        case json, javascript

        init(_ url: URL) { self = url.pathExtension.lowercased() == "js" ? .javascript : .json }
    }

    public enum Kind: Sendable {
        case configuration
        case asset(title: String, maintainers: [JSONValue])
        case rule
    }

    public enum ProfileEdit: Sendable {
        case create(String)
        case rename(Int, to: String)
        case duplicate(Int, as: String)
        case move(Int, to: Int)
        case remove(Int)
        case select(Int)
    }

    public struct Machine: Codable, Hashable, Sendable {
        public let multitouch: Bool
        public let editor: URL?
    }

    public struct Global: Codable, Hashable, Sendable {
        public enum Identity: CaseIterable, Codable, Hashable, Sendable {
            case address, serial, location, transport

            var field: MappingField {
                switch self {
                case .address: .deviceAddress
                case .serial: .serialNumber
                case .location: .locationID
                case .transport: .transport
                }
            }

            static let fields = Dictionary(uniqueKeysWithValues: allCases.map { ($0.field.rawValue, $0) })

            public init(from decoder: any Decoder) throws(any Error) {
                let container = try decoder.singleValueContainer()
                let name = try container.decode(String.self)
                self = try DecodingError.require(Self.fields[name], or: .dataCorruptedError(in: container, debugDescription: "Unknown device identifier field \(name)"))
            }

            public func encode(to encoder: any Encoder) throws(any Error) {
                var container = encoder.singleValueContainer()
                try container.encode(field.rawValue)
            }
        }

        public enum Corner: String, Codable, Sendable {
            case topLeft = "top_left"
            case topRight = "top_right"
            case bottomLeft = "bottom_left"
            case bottomRight = "bottom_right"
        }

        public struct Notification: Codable, Hashable, Sendable {
            public let visible: Bool
            public let corner: Corner
            public let respectsVisibleFrame: Bool
            public let showsIcon: Bool
            public let fontSize: Int
        }

        public let identifiers: Set<Identity>
        public let observesApplication: Bool
        public let observesWindow: Bool
        public let observesElement: Bool
        public let eventTapFallback: Bool
        public let filtersDeviceEvents: Bool
        public let prioritizesModifiers: Bool
        public let sleepDelay: Duration
        public let showsMenu: Bool
        public let showsProfile: Bool
        public let checksUpdates: Bool
        public let language: String?
        public let additionalMenuItems: Bool
        public let confirmsQuit: Bool
        public let unsafeUI: Bool
        public let notification: Notification
    }

    public struct Device: Codable, Hashable, Sendable {
        public enum Axis: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
            case x, y
            case horizontal = "horizontal_wheel"
            case vertical = "vertical_wheel"
        }

        public enum Pair: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable { case xy, wheels }

        public struct Stick: Codable, Hashable, Sendable {
            public let deadZone: Double
            public let deltaThreshold: Double
            public let continuedThreshold: Double
            public let interval: Duration
        }

        public let pattern: DevicePattern
        public let ignored: Bool
        public let mirrorsCapsLock: Bool
        public let swapsISOKeys: Bool
        public let ignoresVendorEvents: Bool
        public let builtIn: Bool
        public let disablesBuiltIn: Bool
        public let motionScale: Double
        public let wheelScale: Double
        public let swapped: Set<Pair>
        public let flipped: Set<Axis>
        public let discarded: Set<Axis>
        public let swapsSticks: Bool
        public let movement: Stick
        public let wheels: Stick
        public let formulas: [Axis: RuleExpression]
    }

    public struct Profile: Sendable {
        public struct Options: Codable, Hashable, Sendable {
            public let keyboard: KeyboardReport.StandardType?
            public let mouseKeyScale: Double
            public let showsStickyModifiers: Bool
            public let ignoresPointers: Bool
            public let openDelay: Duration
            public let devices: [Device]
        }

        public let name: String
        public internal(set) var selected: Bool
        public let options: Options
        public internal(set) var snapshot: RuleSnapshot<MappingAction>
        var origins: [UUID: MappingValue]
        public var paths: [UUID: [String]] { origins.mapValues(\.path) }

        public func rules(matching query: String) -> [MappingRule<MappingAction>] {
            snapshot.rules.filter { rule in
                query.isEmpty || rule.name.localizedStandardContains(query) || rule.notes?.localizedStandardContains(query) == true || origins[rule.id]?.contains(query) == true
            }
        }

        public func projecting<Action: Codable & Hashable & Sendable>(_ transform: (MappingAction) -> Action) -> RuleSnapshot<Action> { snapshot.map { transform($0.action) } }
    }

    public let kind: Kind
    public private(set) var source: Data
    public let format: Format
    public let global: Global
    public let machines: [String: Machine]
    public private(set) var profiles: [Profile]
    public let refusals: [MappingRefusal]
    public var current: Profile? { profiles.first(where: \.selected) ?? profiles.first }
    private var root: JSONValue

    public init(_ source: Data, format: Format = .json) throws(MappingRefusal) {
        let root: JSONValue
        switch format {
        case .json: root = try Self.parse(source)
        case .javascript:
            let script = try MappingRefusal.require(String(data: source, encoding: .utf8), or: MappingRefusal([], .malformed))
            root = try Self.evaluate(script, mode: .document).value
        }
        let input = MappingValue(root)
        let global = try (input[.global] ?? MappingValue(.object([:]))).global
        self.root = root
        self.source = source
        self.format = format
        self.global = global
        let records: [String: JSONValue] = try input[.machineSpecific]?.record() ?? [:]
        let values: [(String, Machine)] = try records.map { key, item throws(MappingRefusal) in
            let fields = MappingValue(item, at: [MappingField.machineSpecific.rawValue, key])
            _ = try fields.record()
            let editor: URL? = try fields[.externalEditorPath].map { path throws(MappingRefusal) in try URL(filePath: path.string) }
            return try (key, Machine(multitouch: fields[.multitouch]?.boolean ?? false, editor: editor))
        }
        machines = Dictionary(uniqueKeysWithValues: values)
        var issues: [MappingRefusal] = []
        switch (input[.profiles], input[.title], input[.manipulators] ?? input[.evalJS]) {
        case (let list?, _, _):
            kind = .configuration
            let entries = try list.entries()
            let profiles = entries.isEmpty ? [MappingValue(.mapping([.name: .string("Default profile"), .selected: .bool(true)]))] : entries
            self.profiles = try profiles.map { profile throws(MappingRefusal) in try profile.profile(issues: &issues) }
        case (nil, let title?, _):
            let name = try title.string
            let maintainers = try input[.maintainers]?.entries().map(\.value) ?? []
            kind = .asset(title: name, maintainers: maintainers)
            profiles = try [input.profile(asset: input.field(.rules).entries(), name: name, issues: &issues)]
        case (nil, nil, .some):
            kind = .rule
            let rule = MappingValue(root.applying(.mapping([.enabled: .bool(true)])))
            profiles = try [input.profile(asset: [rule], name: input[.description]?.string ?? "", issues: &issues)]
        default: throw input.refusal(.malformed)
        }
        refusals = issues
    }

    public func selecting(_ name: String) throws(MappingRefusal) -> Self {
        let index = try MappingRefusal.require(profiles.firstIndex { $0.name == name }, or: MappingRefusal([MappingField.profiles.rawValue], .unknownName(name)))
        return try editing(.select(index))
    }

    public func editing(_ edit: ProfileEdit) throws(MappingRefusal) -> Self {
        let invalid = MappingRefusal([MappingField.profiles.rawValue], .unsupported)
        try MappingRefusal.require(format == .json, invalid)
        let entries = try MappingRefusal.require(root[.profiles]?.array, or: invalid)
        var rows = entries.isEmpty ? [JSONValue.mapping([.name: .string(profiles.first?.name ?? ""), .selected: .bool(true)])] : entries
        func position(_ index: Int) throws(MappingRefusal) -> Int {
            try MappingRefusal.require(rows.indices.contains(index), MappingRefusal([MappingField.profiles.rawValue, String(index)], .missing))
            return index
        }
        switch edit {
        case .select(let choice): return try selecting(position(choice), in: rows)
        case .create(let name): rows.append(.mapping([.name: .string(name)]))
        case .rename(let choice, let name):
            let index = try position(choice)
            rows[index] = rows[index].applying(.mapping([.name: .string(name)]))
        case .duplicate(let choice, let name):
            let copy = try rows[position(choice)].applying(.mapping([.name: .string(name), .selected: .bool(false)]))
            rows.append(copy)
        case .move(let choice, let offset):
            let indices = try (position(choice), position(offset))
            let value = rows.remove(at: indices.0)
            rows.insert(value, at: indices.1)
        case .remove(let choice):
            try MappingRefusal.require(rows.count > 1, invalid)
            let index = try position(choice)
            rows.remove(at: index)
        }
        return try Self(Self.data(root.applying(.mapping([.profiles: .array(rows)]))))
    }

    private func selecting(_ index: Int, in rows: [JSONValue]) throws(MappingRefusal) -> Self {
        var result = self
        result.profiles = profiles.enumerated().map { offset, profile in
            var updated = profile
            updated.selected = offset == index
            return updated
        }
        let edited = rows.enumerated().map { offset, row in row.applying(.mapping([.selected: .bool(offset == index)])) }
        result.root = root.applying(.mapping([.profiles: .array(edited)]))
        result.source = try Self.data(result.root)
        return result
    }

    public func replacing(_ rule: MappingRule<MappingAction>) throws(MappingRefusal) -> Self {
        let index = try MappingRefusal.require(profiles.firstIndex { $0.origins[rule.id] != nil }, or: MappingRefusal([], .missing))
        let path = try MappingRefusal.require(profiles[index].origins[rule.id]?.path, or: MappingRefusal([], .missing))
        try MappingRefusal.require(format == .json && (rule.enabled || !path.isEmpty), MappingRefusal(path, .unsupported))
        let encoded = try RuleEncoding(path: path).encode(rule)
        func updated(_ value: JSONValue, at fields: ArraySlice<String>) throws(MappingRefusal) -> JSONValue {
            switch (fields.first, value) {
            case (nil, _): return encoded
            case (let key?, .object(var object)):
                let current = try MappingRefusal.require(object[key], or: MappingRefusal(path, .missing))
                object[key] = try updated(current, at: fields.dropFirst())
                return .object(object)
            case (let key?, .array(var rows)):
                let offset = try MappingRefusal.require(Int(key), or: MappingRefusal(path, .malformed))
                try MappingRefusal.require(rows.indices.contains(offset), MappingRefusal(path, .missing))
                rows[offset] = try updated(rows[offset], at: fields.dropFirst())
                return .array(rows)
            default: throw MappingRefusal(path, .malformed)
            }
        }
        var result = self
        result.root = try updated(root, at: path[...])
        result.source = try Self.data(result.root)
        result.profiles[index].snapshot[rule: rule.id] = rule
        result.profiles[index].origins[rule.id] = MappingValue(encoded, at: path)
        return result
    }

    public func installing(_ asset: Self, rules: Set<UUID>? = nil) throws(MappingRefusal) -> Self {
        let selected = try MappingRefusal.require(profiles.firstIndex { $0.selected } ?? profiles.indices.first, or: MappingRefusal([MappingField.profiles.rawValue], .missing))
        var rows = try MappingRefusal.require(root[.profiles]?.array, or: MappingRefusal([MappingField.profiles.rawValue], .unsupported))
        try MappingRefusal.require(rows.indices.contains(selected) && format == .json, MappingRefusal([MappingField.profiles.rawValue], .unsupported))
        let distributed: Profile? =
            switch asset.kind {
            case .configuration: nil
            case .asset, .rule: asset.current
            }
        let profile = try MappingRefusal.require(distributed, or: MappingRefusal([MappingField.rules.rawValue], .unsupported))
        let chosen: Set<UUID>
        switch rules {
        case let subset?:
            try MappingRefusal.require(subset.isSubset(of: profile.origins.keys), MappingRefusal([MappingField.rules.rawValue], .missing))
            chosen = subset
        case nil:
            try asset.refusals.first?.raise()
            chosen = Set(profile.origins.keys)
        }
        let additions = profile.snapshot.rules.filter { chosen.contains($0.id) }.compactMap { rule in profile.origins[rule.id]?.value.applying(.mapping([.enabled: .bool(true)])) }
        let previous = rows[selected][.complexModifications]?[.rules]?.array ?? []
        rows[selected] = rows[selected].applying(.mapping([.complexModifications: .mapping([.rules: .array(additions + previous)])]))
        return try Self(Self.data(root.applying(.mapping([.profiles: .array(rows)]))))
    }

    public static func userConfiguration(environment: [String: String] = ProcessInfo.processInfo.environment, manager: FileManager = .default) -> DocumentReference {
        let home = environment["HOME"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? manager.homeDirectoryForCurrentUser
        let folder = environment["XDG_CONFIG_HOME"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? home.appending(path: ".config")
        return DocumentReference(folder.appending(path: "karabiner/karabiner.json"))
    }

    public static func machineIdentifier(at file: URL = URL(filePath: "/Library/Application Support/org.pqrs/tmp/karabiner_machine_identifier.json")) -> String {
        let fallback = "krbn-empty-machine-identifier"
        do {
            let record = try file.contents(maximumBytes: documentLimit).map(parse)
            let identifier = record?[.machineIdentifier]?.string ?? ""
            return identifier.isEmpty ? fallback : identifier
        } catch { return fallback }
    }

    public func currentMachine(identifier: String = MappingDocument.machineIdentifier()) -> Machine? { machines[identifier] }

    public static func read(_ document: DocumentReference) throws(MappingRefusal) -> Self {
        let url = document.url
        let source = try Result { () throws(FileError) in try [url].withSecurityScope { () throws(FileError) in try url.contents(maximumBytes: documentLimit) } }.mapError { failure in
            MappingRefusal([], .document(failure.localizedDescription))
        }.get()
        let data = try MappingRefusal.require(source, or: MappingRefusal([], .missing))
        return try Self(data, format: Format(document.url))
    }

    public static func userRevisions(environment: [String: String] = ProcessInfo.processInfo.environment, manager: FileManager = .default) throws(MappingRefusal) -> [DocumentReference] {
        let folder = userConfiguration(environment: environment, manager: manager).url.deletingLastPathComponent().appending(path: "automatic_backups", directoryHint: .isDirectory)
        return try revisions(in: folder, manager: manager)
    }

    public static func revisions(in folder: URL, manager: FileManager = .default) throws(MappingRefusal) -> [DocumentReference] {
        do {
            let urls = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let dated: [URL] = urls.filter { url in url.lastPathComponent.wholeMatch(of: /karabiner_[0-9]{8}\.json/) != nil }
            let newestFirst: [URL] = dated.sorted { first, second in first.lastPathComponent > second.lastPathComponent }
            return newestFirst.map { url in DocumentReference(url) }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return [] } catch { throw MappingRefusal([], .document(error.localizedDescription)) }
    }

    public static func fetch(_ url: URL) async throws(MappingRefusal) -> Self {
        do {
            let (stream, response) = try await URLSession.shared.bytes(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            try MappingRefusal.require((200..<300).contains(status), MappingRefusal([], .document(HTTPURLResponse.localizedString(forStatusCode: status))))
            try MappingRefusal.require(response.expectedContentLength <= Int64(documentLimit), MappingRefusal([], .sizeLimit(documentLimit)))
            let bytes = try await Data(stream.prefix(documentLimit + 1))
            try MappingRefusal.require(bytes.count <= documentLimit, MappingRefusal([], .sizeLimit(documentLimit)))
            return try Self(bytes, format: Format(url))
        } catch let issue as MappingRefusal { throw issue } catch { throw MappingRefusal([], .document(error.localizedDescription)) }
    }

    public static func location(for url: URL) throws(MappingRefusal) -> URL {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let nested = components?.queryItems?.first { $0.name == "url" }?.value
        let route = (components?.scheme, components?.host, components?.path)
        switch route {
        case ("karabiner", "karabiner", "/assets/complex_modifications/import"): return try MappingRefusal.require(nested.flatMap { URL(string: $0) }, or: MappingRefusal(["url"], .malformed))
        default: throw MappingRefusal([], .unsupported)
        }
    }

    static let documentLimit = 64 * 1024 * 1024

    static func parse(_ data: Data) throws(MappingRefusal) -> JSONValue {
        try MappingRefusal.require(data.count <= documentLimit, MappingRefusal([], .sizeLimit(documentLimit)))
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        do { return try decoder.decode(JSONValue.self, from: data) } catch { throw MappingRefusal([], .document(String(describing: error))) }
    }

    static func data(_ value: JSONValue) throws(MappingRefusal) -> Data {
        let encoder = JSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let data = try Result { try encoder.encode(value) }.mapError { error in MappingRefusal([], .document(String(describing: error))) }.get()
        try MappingRefusal.require(data.count <= documentLimit, MappingRefusal([], .sizeLimit(documentLimit)))
        return data
    }
}
