internal import Algorithms
public import AppKit
internal import CasePathsCore
internal import Encoding
internal import Files
public import Foundation
internal import OrderedCollections
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

private struct KeyedValue<Value: Decodable>: DecodableWithConfiguration {
    let value: Value?

    init(from decoder: any Decoder, configuration key: StringCodingKey) throws(any Error) { value = try decoder.container(keyedBy: StringCodingKey.self).decodeIfPresent(Value.self, forKey: key) }
}

private struct Flag: Decodable {
    let value: Bool

    init(from decoder: any Decoder) throws(any Error) {
        let container = try decoder.singleValueContainer()
        value = try container.decodeIfMatching(Bool.self) ?? container.decodeIfMatching(Double.self).map { number in number != 0 } ?? NSString(string: container.decode(String.self)).boolValue
    }
}

private struct TypeEntry: Decodable {
    private enum CodingKeys: String, CodingKey {
        case identifier = "UTTypeIdentifier"
        case tags = "UTTypeTagSpecification"
        case role = "CFBundleTypeRole"
        case extensions = "CFBundleTypeExtensions"
        case contentTypes = "LSItemContentTypes"
        case schemes = "CFBundleURLSchemes"
    }

    let identifier: String?
    let tags: [String: OneOrMany<String>]?
    let role: String?
    let extensions: [String]?
    let contentTypes: [String]?
    let schemes: [String]?
}

private struct BundleInfo: Decodable {
    let metadata: Installation.Info

    init(from decoder: any Decoder) throws(any Error) {
        let plist = try decoder.container(keyedBy: StringCodingKey.self)
        let text = { (key: String) throws(any Error) -> String? in try plist.decode(forKey: StringCodingKey(stringValue: key)) }
        let flag = { (key: String) throws(any Error) -> Bool? in try plist.decodeIfPresent(Flag.self, forKey: StringCodingKey(stringValue: key))?.value }
        let entries = { (key: String) throws(any Error) -> [TypeEntry]? in try plist.decode(forKey: StringCodingKey(stringValue: key)) }
        let policies: [(key: String, policy: NSApplication.ActivationPolicy)] = [("LSBackgroundOnly", .prohibited), ("LSUIElement", .accessory)]
        let declarations: [TypeEntry] = try (entries("UTExportedTypeDeclarations") ?? []) + (entries("UTImportedTypeDeclarations") ?? [])
        let declared: [String: [String]] = Dictionary(
            declarations.compactMap { declaration in declaration.identifier.map { identifier in (identifier, declaration.tags?[UTTagClass.filenameExtension.rawValue]?.elements ?? []) } },
            uniquingKeysWith: { first, _ in first })
        let tags = { (entry: TypeEntry) -> [String] in
            (entry.extensions ?? []) + (entry.contentTypes ?? []).flatMap { (content: String) -> [String] in declared[content] ?? UTType(content)?.tags[.filenameExtension] ?? [] }
        }
        let documentTypes = try entries("CFBundleDocumentTypes").map { found in
            OrderedDictionary(grouping: found, by: \.role).map { role, grouped in
                Installation.DocumentType(role: role, extensions: Array(grouped.flatMap(tags).map { tag in tag.lowercased() }.uniqued()))
            }
        }
        let activationPolicy = try policies.map { entry throws(any Error) in (policy: entry.policy, set: try flag(entry.key) == true) }.first(where: \.set)?.policy ?? .regular
        metadata = try Installation.Info(
            identifier: text(kCFBundleIdentifierKey as String), executableName: text(kCFBundleExecutableKey as String), bundleName: text(kCFBundleNameKey as String),
            version: text("CFBundleShortVersionString"), build: text(kCFBundleVersionKey as String), scriptingDefinitionFile: text("OSAScriptingDefinition"),
            scriptingDefinitionIsDynamic: flag("OSAScriptingDefinitionIsDynamic") == true, activationPolicy: activationPolicy, documentTypes: documentTypes,
            urlSchemes: entries("CFBundleURLTypes").map { found in Array(found.flatMap { entry in entry.schemes ?? [] }.uniqued()) }, multipleInstancesProhibited: flag("LSMultipleInstancesProhibited")
        )
    }
}

@dynamicMemberLookup public struct Installation: Encodable, Hashable, Sendable {
    public struct DocumentType: Encodable, Hashable, Sendable {
        public let role: String?
        public let extensions: [String]
    }

    public struct Info: Encodable, Hashable, Sendable {
        private enum CodingKeys: CodingKey {
            case bundleName
            case version
            case build
            case documentTypes
            case urlSchemes
            case multipleInstancesProhibited
        }

        fileprivate let identifier: String?
        let executableName: String?
        public let bundleName: String?
        public let version: String?
        public let build: String?
        let scriptingDefinitionFile: String?
        let scriptingDefinitionIsDynamic: Bool
        public let activationPolicy: NSApplication.ActivationPolicy
        public let documentTypes: [DocumentType]?
        public let urlSchemes: [String]?
        public let multipleInstancesProhibited: Bool?
    }

    private enum CodingKeys: CodingKey {
        case url
        case executable
        case identifier
        case name
        case scriptable
        case activationPolicy
        case quarantine
        case appIntents
        case unreadable
    }

    public let url: URL
    public let identifier: String
    public let name: String
    public let executable: URL?
    public let architectures: Set<Int32>?
    private let info: Info
    private let plist: Data

    private var quarantineInfo: Result<Quarantine?, ApplicationError> {
        Result { () throws(ApplicationError) in
            try ApplicationError.catching { try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties.map(Quarantine.init) }
        }
    }

    public var quarantine: Quarantine? { quarantineInfo[case: \.success].flatMap(\.self) }
    public var isScriptable: Bool { get throws(ApplicationError) { try ApplicationError.catching { try url.resourceValues(forKeys: [.applicationIsScriptableKey]).applicationIsScriptable == true } } }
    public var appIntents: [AppIntent] { get throws(ApplicationError) { try Bundle(url: url).map(AppIntent.declared(by:)) ?? [] } }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Info, Value>) -> Value { info[keyPath: keyPath] }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(plist)
    }

    public func encode(to encoder: any Encoder) throws(any Error) { try encode(to: encoder, includingAppIntents: true) }

    package func encode(to encoder: any Encoder, includingAppIntents: Bool) throws(any Error) {
        try info.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let scriptable = Result { () throws(ApplicationError) in try isScriptable }
        let quarantine = quarantineInfo
        let intents = includingAppIntents ? Result { () throws(ApplicationError) in try appIntents } : nil
        let unreadable = [scriptable[case: \.failure], quarantine[case: \.failure], intents?[case: \.failure]].compactMap(\.self)
        let policy: String =
            switch info.activationPolicy {
            case .regular: "regular"
            case .accessory: "accessory"
            case .prohibited: "prohibited"
            @unknown default: String(info.activationPolicy.rawValue)
            }
        try fields.encode(url, forKey: .url)
        try fields.encodeIfPresent(executable, forKey: .executable)
        try fields.encode(identifier, forKey: .identifier)
        try fields.encode(name, forKey: .name)
        try fields.encodeIfPresent(scriptable[case: \.success], forKey: .scriptable)
        try fields.encode(policy, forKey: .activationPolicy)
        try fields.encodeIfPresent(quarantine[case: \.success].flatMap(\.self), forKey: .quarantine)
        try fields.encodeIfPresent(intents?[case: \.success], forKey: .appIntents)
        try fields.encodeIfPresent(unreadable.isEmpty ? nil : unreadable, forKey: .unreadable)
    }
}

extension Installation {
    public init(at url: URL) throws(ApplicationError) { try self.init(resolvedDirectory: Self.resolvedBundle(url)) }

    public init?(bundleIdentifier: String) throws(ApplicationError) {
        switch NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
        case let url?: try self.init(at: url)
        case nil: return nil
        }
    }

    init(resolvedDirectory bundle: URL) throws(ApplicationError) {
        let application = Bundle(url: bundle)
        let read: (plist: Data, info: Info)? = try application.flatMap { _ throws(ApplicationError) in
            try ApplicationError.catching {
                try bundle.ifPresent { try Data(contentsOf: Self.infoPlist(in: bundle)) }.map { plist in (plist, try PropertyListDecoder().decode(BundleInfo.self, from: plist).metadata) }
            }
        }
        let name =
            application?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? application?.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String
            ?? bundle.deletingPathExtension().lastPathComponent
        self =
            switch (read, read?.info.identifier) {
            case ((let plist, let info)?, let identifier?):
                Self(
                    url: bundle, identifier: identifier, name: name, executable: info.executableName.flatMap { _ in application?.executableURL },
                    architectures: application?.executableArchitectures.map { architectures in Set(architectures.map(\.int32Value)) }, info: info, plist: plist)
            case (nil, _), (_, nil): throw .absent
            }
    }

    public func runs(_ instance: NSRunningApplication) -> Bool { !instance.isTerminated && instance.bundleIdentifier == identifier && instance.bundleURL.map(Self.resolvedDirectory) == url }

    func isNamed(_ text: String) -> Bool { [name, url.lastPathComponent].contains { title in title.localizedStandardContains(text) } }

    public func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(ApplicationError) -> Value? {
        try ApplicationError.catching { try PropertyListDecoder().decode(KeyedValue<Value>.self, from: plist, configuration: StringCodingKey(stringValue: key)).value }
    }

    static func resolvedBundle(_ url: URL) throws(ApplicationError) -> URL {
        try ApplicationError.catching {
            let alias = try url.ifPresent { try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true }
            let directory = try alias == true ? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) : url
            return resolvedDirectory(directory)
        }
    }

    static func resolvedDirectory(_ url: URL) -> URL { URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory) }

    static func infoPlist(in bundle: URL) -> URL {
        let wrapped = bundle.appending(components: "WrappedBundle", "Info.plist")
        return FileManager.default.fileExists(atPath: wrapped.path(percentEncoded: false)) ? wrapped : bundle.appending(components: "Contents", "Info.plist")
    }
}
