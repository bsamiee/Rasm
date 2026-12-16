internal import Algorithms
public import AppKit
internal import CasePathsCore
package import Encoding
internal import Files
public import Foundation
internal import OrderedCollections
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

private struct Flag: Decodable {
    let value: Bool

    init(from decoder: any Decoder) throws(DecodingError) {
        value = try DecodingError.converting(at: decoder.codingPath) {
            let container = try decoder.singleValueContainer()
            return try container.decodeIfMatching(Bool.self) ?? container.decodeIfMatching(Double.self).map { number in number != 0 } ?? NSString(string: container.decode(String.self)).boolValue
        }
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
        package let executableName: String?
        public let bundleName: String?
        public let version: String?
        public let build: String?
        package let scriptingDefinitionFile: String?
        package let scriptingDefinitionIsDynamic: Bool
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
        case unread
    }

    public let url: URL
    public let identifier: String
    public let name: String
    public let executable: URL?
    package let quarantine: Quarantine?
    private let info: Info
    private let plist: Data
    private let scriptability: Result<Bool, ApplicationError>
    private let intents: Result<[AppIntent], ApplicationError>

    package var scriptable: Bool { get throws(ApplicationError) { try scriptability.get() } }
    package var appIntents: [AppIntent] { get throws(ApplicationError) { try intents.get() } }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Info, Value>) -> Value { info[keyPath: keyPath] }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(plist)
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(info, at: encoder.codingPath) { try info.encode(to: encoder) }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let unread: [ApplicationError] = [scriptability[case: \.failure], intents[case: \.failure]].compactMap(\.self)
        let policy: String =
            switch info.activationPolicy {
            case .regular: "regular"
            case .accessory: "accessory"
            case .prohibited: "prohibited"
            @unknown default: String(info.activationPolicy.rawValue)
            }
        try fields.encodeField(url, forKey: .url)
        try fields.encodeField(executable, forKey: .executable)
        try fields.encodeField(identifier, forKey: .identifier)
        try fields.encodeField(name, forKey: .name)
        try fields.encodeField(scriptability[case: \.success], forKey: .scriptable)
        try fields.encodeField(policy, forKey: .activationPolicy)
        try fields.encodeField(quarantine, forKey: .quarantine)
        try fields.encodeField(intents[case: \.success], forKey: .appIntents)
        try fields.encodeField(unread.isEmpty ? nil : unread, forKey: .unread)
    }
}

private struct BundleInfo: Decodable {
    let metadata: Installation.Info

    init(from decoder: any Decoder) throws(DecodingError) {
        let plist = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: StringCodingKey.self) }
        let text = { (key: String) throws(DecodingError) -> String? in try plist.decodeField(forKey: StringCodingKey(stringValue: key)) }
        let flag = { (key: String) throws(DecodingError) -> Bool? in try plist.decodeField(forKey: StringCodingKey(stringValue: key), as: Flag?.self)?.value }
        let entries = { (key: String) throws(DecodingError) -> [TypeEntry]? in try plist.decodeField(forKey: StringCodingKey(stringValue: key)) }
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
        let activationPolicy = try policies.map { entry throws(DecodingError) in (policy: entry.policy, set: try flag(entry.key) == true) }.first(where: \.set)?.policy ?? .regular
        metadata = try Installation.Info(
            identifier: text(kCFBundleIdentifierKey as String), executableName: text(kCFBundleExecutableKey as String), bundleName: text(kCFBundleNameKey as String),
            version: text("CFBundleShortVersionString"), build: text(kCFBundleVersionKey as String), scriptingDefinitionFile: text("OSAScriptingDefinition"),
            scriptingDefinitionIsDynamic: flag("OSAScriptingDefinitionIsDynamic") == true, activationPolicy: activationPolicy, documentTypes: documentTypes,
            urlSchemes: entries("CFBundleURLTypes").map { found in Array(found.flatMap { entry in entry.schemes ?? [] }.uniqued()) }, multipleInstancesProhibited: flag("LSMultipleInstancesProhibited")
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    package init(at url: URL, matching predicate: NSPredicate = NSPredicate(value: true)) throws(ApplicationError) { try self.init(resolvedDirectory: Self.resolvedBundle(url), matching: predicate) }

    init(resolvedDirectory bundle: URL, matching predicate: NSPredicate = NSPredicate(value: true)) throws(ApplicationError) {
        let application = Bundle(url: bundle)
        let read: (plist: Data, info: Info)? = try application.flatMap { _ throws(ApplicationError) in
            try ApplicationError.catching {
                try bundle.ifPresent { try Data(contentsOf: Self.infoPlist(in: bundle)) }.map { plist in (plist, try PropertyListDecoder().decode(BundleInfo.self, from: plist).metadata) }
            }
        }
        let values: Result<URLResourceValues, ApplicationError> = Result { () throws(ApplicationError) in
            try ApplicationError.catching { try bundle.resourceValues(forKeys: [.applicationIsScriptableKey, .quarantinePropertiesKey]) }
        }
        let name =
            application?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? application?.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String
            ?? bundle.deletingPathExtension().lastPathComponent
        let quarantine = values[case: \.success]?.quarantineProperties.map(Quarantine.init)
        let scriptability: Result<Bool, ApplicationError> = values.map { resources in resources.applicationIsScriptable == true }
        self =
            switch (read, read?.info.identifier) {
            case ((let plist, let info)?, let identifier?) where Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: bundle):
                Self(
                    url: bundle, identifier: identifier, name: name, executable: info.executableName.flatMap { _ in application?.executableURL }, quarantine: quarantine, info: info, plist: plist,
                    scriptability: scriptability, intents: Result { () throws(ApplicationError) in try application.map(AppIntent.declared(by:)) ?? [] })
            case (.some, .some): throw .init(.outsideScope)
            case (nil, _), (_, nil): throw .init(.absent)
            }
    }

    package func runs(_ instance: NSRunningApplication) -> Bool { instance.bundleIdentifier == identifier && instance.bundleURL.map(Self.resolvedDirectory) == url }

    func matches(_ predicate: NSPredicate) -> Bool { Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: url) }

    package static func matches(_ predicate: NSPredicate, bundleIdentifier: String?, displayName: String? = nil, bundle: URL? = nil) -> Bool {
        predicate.evaluate(
            with: [NSMetadataItemCFBundleIdentifierKey: bundleIdentifier, NSMetadataItemDisplayNameKey: displayName, NSMetadataItemFSNameKey: bundle?.lastPathComponent].compactMapValues(\.self))
    }

    package func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(ApplicationError) -> Value? {
        try ApplicationError.catching {
            try (unsafe PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])?[key].map { value in
                try PropertyListDecoder().decode(Value.self, from: PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0))
            }
        }
    }

    static func resolvedBundle(_ url: URL) throws(ApplicationError) -> URL {
        try ApplicationError.catching {
            let alias = try url.ifPresent { try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true }
            let directory = try alias == true ? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) : url
            return resolvedDirectory(directory)
        }
    }

    static func resolvedDirectory(_ url: URL) -> URL { URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory) }

    static func infoPlist(in bundle: URL) -> URL { bundle.appending(components: "Contents", "Info.plist") }
}

extension URL {
    func entries(conformingTo type: UTType) throws(ApplicationError) -> [URL] {
        try ApplicationError.catching {
            try (ifPresent { try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [.contentTypeKey]) } ?? []).filter { (entry: Self) throws(any Error) -> Bool in
                try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: type) == true
            }.sorted { (first: Self, second: Self) -> Bool in first.lastPathComponent < second.lastPathComponent }
        }
    }
}
