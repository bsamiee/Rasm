internal import Algorithms
package import AppKit
internal import CasePathsCore
internal import Encoding
package import Errors
internal import Files
package import Foundation
internal import OrderedCollections
package import Trust
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

struct OneOrMany<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        elements = try value.decodeIfMatching([Element].self) ?? [value.decode(Element.self)]
    }
}

private struct Flag: Decodable {
    let value: Bool

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try container.decodeIfMatching(Bool.self) ?? container.decodeIfMatching(Double.self).map { number in number != 0 } ?? NSString(string: container.decode(String.self)).boolValue
    }
}

private struct TypeEntry: Decodable {
    private enum CodingKeys: String, CodingKey {
        case identifier = "UTTypeIdentifier", tags = "UTTypeTagSpecification", role = "CFBundleTypeRole", extensions = "CFBundleTypeExtensions", contentTypes = "LSItemContentTypes"
        case schemes = "CFBundleURLSchemes"
    }

    let identifier: String?
    let tags: [String: OneOrMany<String>]?
    let role: String?
    let extensions: [String]?
    let contentTypes: [String]?
    let schemes: [String]?
}

@dynamicMemberLookup package struct Installation: Encodable, Hashable, Sendable {
    package struct DocumentType: Encodable, Hashable, Sendable {
        package let role: String?
        package let extensions: [String]
    }

    package struct Info: Encodable, Hashable, Sendable {
        private enum CodingKeys: CodingKey { case bundleName, version, build, documentTypes, urlSchemes, multipleInstancesProhibited }

        fileprivate let identifier: String?
        package let executableName: String?
        package let bundleName: String?
        package let version: String?
        package let build: String?
        package let scriptingDefinitionFile: String?
        package let scriptingDefinitionIsDynamic: Bool
        package let activationPolicy: NSApplication.ActivationPolicy
        package let documentTypes: [DocumentType]?
        package let urlSchemes: [String]?
        package let multipleInstancesProhibited: Bool?
    }

    private enum CodingKeys: CodingKey { case url, executable, identifier, name, scriptable, activationPolicy, quarantine, appIntents, unread }

    package let url: URL
    package let identifier: String
    package let name: String
    package let executable: URL?
    package let quarantine: Quarantine?
    private let info: Info
    private let plist: Data
    private let scriptability: Result<Bool, DomainError<ApplicationReason>>
    private let intents: Result<[AppIntent], DomainError<ApplicationReason>>

    package var scriptable: Bool { get throws(DomainError<ApplicationReason>) { try scriptability.get() } }
    package var appIntents: [AppIntent] { get throws(DomainError<ApplicationReason>) { try intents.get() } }

    package subscript<Value>(dynamicMember keyPath: KeyPath<Info, Value>) -> Value { info[keyPath: keyPath] }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(plist)
    }

    package func encode(to encoder: any Encoder) throws {
        try info.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let unread: [DomainError<ApplicationReason>] = [scriptability[case: \.failure], intents[case: \.failure]].compactMap(\.self)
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
        try fields.encodeIfPresent(scriptability[case: \.success], forKey: .scriptable)
        try fields.encode(policy, forKey: .activationPolicy)
        try fields.encodeIfPresent(quarantine, forKey: .quarantine)
        try fields.encodeIfPresent(intents[case: \.success], forKey: .appIntents)
        try fields.encodeIfPresent(unread.isEmpty ? nil : unread, forKey: .unread)
    }
}

extension Installation.Info: Decodable {
    package init(from decoder: any Decoder) throws {
        let plist = try decoder.container(keyedBy: StringCodingKey.self)
        let text = { (key: String) throws -> String? in try plist.decodeIfPresent(String.self, forKey: StringCodingKey(stringValue: key)) }
        let flag = { (key: String) throws -> Bool? in try plist.decodeIfPresent(Flag.self, forKey: StringCodingKey(stringValue: key))?.value }
        let entries = { (key: String) throws -> [TypeEntry]? in try plist.decodeIfPresent([TypeEntry].self, forKey: StringCodingKey(stringValue: key)) }
        let policies: [(key: String, policy: NSApplication.ActivationPolicy)] = [("LSBackgroundOnly", .prohibited), ("LSUIElement", .accessory)]
        let declarations: [TypeEntry] = try (entries("UTExportedTypeDeclarations") ?? []) + (entries("UTImportedTypeDeclarations") ?? [])
        let declared: [String: [String]] = Dictionary(
            declarations.compactMap { declaration in declaration.identifier.map { identifier in (identifier, declaration.tags?[UTTagClass.filenameExtension.rawValue]?.elements ?? []) } },
            uniquingKeysWith: { first, _ in first })
        let tags = { (entry: TypeEntry) -> [String] in
            (entry.extensions ?? []) + (entry.contentTypes ?? []).flatMap { (content: String) -> [String] in declared[content] ?? UTType(content)?.tags[.filenameExtension] ?? [] }
        }
        identifier = try text(kCFBundleIdentifierKey as String)
        executableName = try text(kCFBundleExecutableKey as String)
        bundleName = try text(kCFBundleNameKey as String)
        version = try text("CFBundleShortVersionString")
        build = try text(kCFBundleVersionKey as String)
        scriptingDefinitionFile = try text("OSAScriptingDefinition")
        scriptingDefinitionIsDynamic = try flag("OSAScriptingDefinitionIsDynamic") == true
        activationPolicy = try policies.first { entry in try flag(entry.key) == true }?.policy ?? .regular
        documentTypes = try entries("CFBundleDocumentTypes").map { found in
            OrderedDictionary(grouping: found, by: \.role).map { role, grouped in
                Installation.DocumentType(role: role, extensions: Array(grouped.flatMap(tags).map { tag in tag.lowercased() }.uniqued()))
            }
        }
        urlSchemes = try entries("CFBundleURLTypes").map { found in Array(found.flatMap { entry in entry.schemes ?? [] }.uniqued()) }
        multipleInstancesProhibited = try flag("LSMultipleInstancesProhibited")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    package init(at url: URL, matching predicate: NSPredicate = NSPredicate(value: true)) throws(DomainError<ApplicationReason>) {
        try self.init(resolvedDirectory: Self.resolvedBundle(url), matching: predicate)
    }

    init(resolvedDirectory bundle: URL, matching predicate: NSPredicate = NSPredicate(value: true)) throws(DomainError<ApplicationReason>) {
        let path = bundle.path(percentEncoded: false)
        let read: (plist: Data, info: Info)? = try DomainError<ApplicationReason>.catching(subject: path) {
            try bundle.ifPresent { try Data(contentsOf: Self.infoPlist(in: bundle)) }.map { plist in (plist, try PropertyListDecoder().decode(Info.self, from: plist)) }
        }
        let application = Bundle(url: bundle)
        let values: Result<URLResourceValues, DomainError<ApplicationReason>> = Result { () throws(DomainError<ApplicationReason>) in
            try DomainError<ApplicationReason>.catching(subject: path) { try bundle.resourceValues(forKeys: [.localizedNameKey, .applicationIsScriptableKey, .quarantinePropertiesKey]) }
        }
        let (name, quarantine) = (values[case: \.success]?.localizedName ?? bundle.deletingPathExtension().lastPathComponent, values[case: \.success]?.quarantineProperties.map(Quarantine.init))
        let scriptability: Result<Bool, DomainError<ApplicationReason>> = values.map { resources in resources.applicationIsScriptable == true }
        self =
            switch (read, read?.info.identifier) {
            case let ((plist, info)?, identifier?) where Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: bundle):
                Self(
                    url: bundle, identifier: identifier, name: name, executable: info.executableName.flatMap { _ in application?.executableURL }, quarantine: quarantine, info: info, plist: plist,
                    scriptability: scriptability, intents: Result { () throws(DomainError<ApplicationReason>) in try application.map(AppIntent.declared(by:)) ?? [] })
            case (.some, .some): throw .init(subject: name, reason: .outsideScope)
            case (nil, _), (_, nil): throw .init(subject: "bundle identifier of \(path)", reason: .absent)
            }
    }

    package func runs(_ instance: NSRunningApplication) -> Bool { instance.bundleIdentifier == identifier && instance.bundleURL.map(Self.resolvedDirectory) == url }

    func matches(_ predicate: NSPredicate) -> Bool { Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: url) }

    package static func matches(_ predicate: NSPredicate, bundleIdentifier: String?, displayName: String? = nil, bundle: URL? = nil) -> Bool {
        switch bundleIdentifier {
        case let identifier?:
            predicate.evaluate(
                with: [NSMetadataItemCFBundleIdentifierKey: identifier, NSMetadataItemDisplayNameKey: displayName, NSMetadataItemFSNameKey: bundle?.lastPathComponent].compactMapValues(\.self))
        case nil: false
        }
    }

    package func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(DomainError<ApplicationReason>) -> Value? {
        try DomainError<ApplicationReason>.catching(subject: url.path(percentEncoded: false)) {
            try (unsafe PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])?[key].map { value in
                try PropertyListDecoder().decode(Value.self, from: PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0))
            }
        }
    }

    static func resolvedBundle(_ url: URL) throws(DomainError<ApplicationReason>) -> URL {
        try resolvedDirectory(DomainError<ApplicationReason>.catching(subject: url.path(percentEncoded: false)) { try URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) })
    }

    static func resolvedDirectory(_ url: URL) -> URL { URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory) }

    static func infoPlist(in bundle: URL) -> URL { bundle.appending(components: "Contents", "Info.plist") }
}

extension URL {
    func entries(conformingTo type: UTType) throws(DomainError<ApplicationReason>) -> [URL] {
        try DomainError<ApplicationReason>.catching(subject: path(percentEncoded: false)) {
            try (ifPresent { try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [.contentTypeKey]) } ?? []).filter { (entry: Self) throws -> Bool in
                try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: type) == true
            }.sorted { (first: Self, second: Self) -> Bool in first.lastPathComponent < second.lastPathComponent }
        }
    }
}
