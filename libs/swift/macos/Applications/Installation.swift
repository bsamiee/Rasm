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

private struct InfoKey: CodingKey, ExpressibleByStringLiteral {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init(stringLiteral key: String) { stringValue = key }
    init(_ key: CFString) { stringValue = key as String }
    init?(intValue _: Int) { nil }
}

private struct InfoFlag: Decodable {
    let value: Bool

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try container.decodeIfMatching(Bool.self) ?? container.decodeIfMatching(Double.self).map { $0 != 0 } ?? NSString(string: container.decode(String.self)).boolValue
    }
}

private struct InfoList: Decodable {
    let values: [String]

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        values = try container.decodeIfMatching([String].self) ?? [container.decode(String.self)]
    }
}

private struct BundleInfo: Decodable {
    struct DocumentType: Decodable {
        private enum CodingKeys: String, CodingKey {
            case role = "CFBundleTypeRole"
            case extensions = "CFBundleTypeExtensions"
            case contentTypes = "LSItemContentTypes"
        }

        let role: String?
        let extensions: [String]?
        let contentTypes: [String]?
    }

    struct URLType: Decodable {
        private enum CodingKeys: String, CodingKey { case schemes = "CFBundleURLSchemes" }

        let schemes: [String]?
    }

    struct TypeDeclaration: Decodable {
        let identifier: String
        let extensions: [String]

        init(from decoder: any Decoder) throws {
            let declaration = try decoder.container(keyedBy: InfoKey.self)
            let specification: InfoKey = "UTTypeTagSpecification"
            let tags: KeyedDecodingContainer<InfoKey>? =
                try declaration.contains(specification)
                ? declaration.nestedContainer(keyedBy: InfoKey.self, forKey: specification)
                : nil
            identifier = try declaration.decode(String.self, forKey: "UTTypeIdentifier")
            let filenameExtension = InfoKey(stringValue: UTTagClass.filenameExtension.rawValue)
            let list: InfoList? = try tags?.decodeIfPresent(InfoList.self, forKey: filenameExtension)
            extensions = list?.values ?? []
        }
    }

    let identifier: String?
    let executable: String?
    let bundleName: String?
    let version: String?
    let build: String?
    let scriptingDefinitionFile: String?
    let scriptingDefinitionIsDynamic: InfoFlag?
    let agent: InfoFlag?
    let backgroundOnly: InfoFlag?
    let documentTypes: [DocumentType]?
    let urlTypes: [URLType]?
    let typeDeclarations: [TypeDeclaration]
    let multipleInstancesProhibited: InfoFlag?

    init(from decoder: any Decoder) throws {
        let info = try decoder.container(keyedBy: InfoKey.self)
        identifier = try info.decodeIfPresent(String.self, forKey: InfoKey(kCFBundleIdentifierKey))
        executable = try info.decodeIfPresent(String.self, forKey: InfoKey(kCFBundleExecutableKey))
        bundleName = try info.decodeIfPresent(String.self, forKey: InfoKey(kCFBundleNameKey))
        version = try info.decodeIfPresent(String.self, forKey: "CFBundleShortVersionString")
        build = try info.decodeIfPresent(String.self, forKey: InfoKey(kCFBundleVersionKey))
        scriptingDefinitionFile = try info.decodeIfPresent(String.self, forKey: "OSAScriptingDefinition")
        scriptingDefinitionIsDynamic = try info.decodeIfPresent(InfoFlag.self, forKey: "OSAScriptingDefinitionIsDynamic")
        agent = try info.decodeIfPresent(InfoFlag.self, forKey: "LSUIElement")
        backgroundOnly = try info.decodeIfPresent(InfoFlag.self, forKey: "LSBackgroundOnly")
        documentTypes = try info.decodeIfPresent([DocumentType].self, forKey: "CFBundleDocumentTypes")
        urlTypes = try info.decodeIfPresent([URLType].self, forKey: "CFBundleURLTypes")
        let declarationKeys: [InfoKey] = ["UTExportedTypeDeclarations", "UTImportedTypeDeclarations"]
        typeDeclarations = try declarationKeys.flatMap { key throws -> [TypeDeclaration] in
            try info.decodeIfPresent([TypeDeclaration].self, forKey: key) ?? []
        }
        multipleInstancesProhibited = try info.decodeIfPresent(InfoFlag.self, forKey: "LSMultipleInstancesProhibited")
    }
}

package struct Installation: Encodable, Hashable, Sendable {
    package struct DocumentType: Encodable, Hashable, Sendable {
        package let role: String?
        package let extensions: [String]
    }

    package struct Listing: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey { case installations, unreadable }

        package let installations: [Installation]
        package let unreadable: [DomainError<ApplicationReason>]

        package init(installations: [Installation], unreadable: [DomainError<ApplicationReason>]) {
            (self.installations, self.unreadable) = (installations, unreadable)
        }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(installations, forKey: .installations)
            try fields.encode(unreadable.map { error in EncodedError(error: error, search: .nest) }, forKey: .unreadable)
        }
    }

    private struct Resources: Hashable, Sendable {
        let name: String?
        let scriptable: Bool
        let quarantine: Quarantine?
    }

    private enum CodingKeys: CodingKey {
        case url, executable, identifier, name, bundleName, version, build, scriptable, activationPolicy, documentTypes, urlSchemes, multipleInstancesProhibited, quarantine
        case appIntents, unread
    }

    package let url: URL
    package let executable: URL?
    package let executableName: String?
    package let identifier: String
    package let bundleName: String?
    package let version: String?
    package let build: String?
    package let scriptingDefinitionFile: String?
    package let scriptingDefinitionIsDynamic: Bool
    package let activationPolicy: NSApplication.ActivationPolicy
    package let documentTypes: [DocumentType]?
    package let urlSchemes: [String]?
    package let multipleInstancesProhibited: Bool?
    private let plistData: Data
    private let resources: Result<Resources, DomainError<ApplicationReason>>
    private let intents: Result<[AppIntent], DomainError<ApplicationReason>>

    package var name: String { resources[case: \.success]?.name ?? url.deletingPathExtension().lastPathComponent }
    package var quarantine: Quarantine? { resources[case: \.success]?.quarantine }
    package var scriptable: Bool { get throws(DomainError<ApplicationReason>) { try resources.get().scriptable } }
    package var appIntents: [AppIntent] { get throws(DomainError<ApplicationReason>) { try intents.get() } }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.executable == rhs.executable && lhs.plistData == rhs.plistData && lhs.resources == rhs.resources && lhs.intents == rhs.intents
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(executable)
        hasher.combine(plistData)
        hasher.combine(resources[case: \.success])
        hasher.combine(intents[case: \.success])
    }

    package func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(DomainError<ApplicationReason>) -> Value? {
        do {
            guard let root = try unsafe PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any], let raw = root[key] else {
                return nil
            }
            let encoded = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
            return try PropertyListDecoder().decode(Value.self, from: encoded)
        } catch {
            throw DomainError<ApplicationReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let unread: [EncodedError] = [resources[case: \.failure], intents[case: \.failure]]
            .compactMap(\.self)
            .map { error in EncodedError(error: error, search: .nest) }
        let read: Resources? = resources[case: \.success]
        let policy: String =
            switch activationPolicy {
                case .regular: "regular"
                case .accessory: "accessory"
                case .prohibited: "prohibited"
                @unknown default: String(activationPolicy.rawValue)
            }
        try fields.encode(url, forKey: .url)
        try fields.encodeIfPresent(executable, forKey: .executable)
        try fields.encode(identifier, forKey: .identifier)
        try fields.encode(name, forKey: .name)
        try fields.encodeIfPresent(bundleName, forKey: .bundleName)
        try fields.encodeIfPresent(version, forKey: .version)
        try fields.encodeIfPresent(build, forKey: .build)
        let scriptable: Bool? = read?.scriptable
        let quarantine: Quarantine? = read?.quarantine
        let resolvedIntents: [AppIntent]? = intents[case: \.success]
        try fields.encodeIfPresent(scriptable, forKey: .scriptable)
        try fields.encode(policy, forKey: .activationPolicy)
        try fields.encodeIfPresent(documentTypes, forKey: .documentTypes)
        try fields.encodeIfPresent(urlSchemes, forKey: .urlSchemes)
        try fields.encodeIfPresent(multipleInstancesProhibited, forKey: .multipleInstancesProhibited)
        try fields.encodeIfPresent(quarantine, forKey: .quarantine)
        try fields.encodeIfPresent(resolvedIntents, forKey: .appIntents)
        if !unread.isEmpty { try fields.encode(unread, forKey: .unread) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    package init(at url: URL) throws(DomainError<ApplicationReason>) {
        try self.init(resolvedDirectory: Self.resolvedBundle(url))
    }

    init(resolvedDirectory bundle: URL) throws(DomainError<ApplicationReason>) {
        let path = bundle.path(percentEncoded: false)
        let (rawPlist, info) = try Self.loadBundleInfo(from: bundle, subject: path)
        guard let rawPlist, let info, let identifier = info.identifier else {
            throw DomainError<ApplicationReason>(subject: "bundle identifier of \(path)", reason: .absent)
        }
        let declared: [String: [String]] = Dictionary(
            info.typeDeclarations.map { declaration in (declaration.identifier, declaration.extensions) },
            uniquingKeysWith: { first, _ in first },
        )
        let documentTypes: [DocumentType]? = info.documentTypes.map { types in
            OrderedDictionary<String?, [BundleInfo.DocumentType]>(grouping: types, by: \.role).map { role, entries in
                let tags: [String] = entries.flatMap { type in
                    (type.extensions ?? []) + (type.contentTypes ?? []).flatMap { content in declared[content] ?? UTType(content)?.tags[.filenameExtension] ?? [] }
                }
                return DocumentType(role: role, extensions: Array(tags.map { tag in tag.lowercased() }.uniqued()))
            }
        }
        let activationPolicy: NSApplication.ActivationPolicy =
            switch (info.backgroundOnly?.value, info.agent?.value) {
                case (true, _): .prohibited
                case (_, true): .accessory
                default: .regular
            }
        let resources: Result<Resources, DomainError<ApplicationReason>> = Result { () throws(DomainError<ApplicationReason>) in
            try Self.loadResources(from: bundle, subject: path)
        }
        let application = Bundle(url: bundle)
        let intents: Result<[AppIntent], DomainError<ApplicationReason>> = Result { () throws(DomainError<ApplicationReason>) in
            try AppIntent.declared(by: application)
        }
        self.init(
            url: bundle,
            executable: info.executable.flatMap { _ in application?.executableURL },
            executableName: info.executable,
            identifier: identifier,
            bundleName: info.bundleName,
            version: info.version,
            build: info.build,
            scriptingDefinitionFile: info.scriptingDefinitionFile,
            scriptingDefinitionIsDynamic: info.scriptingDefinitionIsDynamic?.value == true,
            activationPolicy: activationPolicy,
            documentTypes: documentTypes,
            urlSchemes: info.urlTypes.map { types in Array(types.flatMap { type in type.schemes ?? [] }.uniqued()) },
            multipleInstancesProhibited: info.multipleInstancesProhibited?.value,
            plistData: rawPlist,
            resources: resources,
            intents: intents,
        )
    }

    package init(at url: URL, matching predicate: NSPredicate) throws(DomainError<ApplicationReason>) {
        try self.init(at: url)
        guard Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: self.url) else {
            throw DomainError<ApplicationReason>(subject: name, reason: .outsideScope)
        }
    }

    package func runs(_ instance: NSRunningApplication) -> Bool {
        instance.bundleIdentifier == identifier && instance.bundleURL.map(Self.resolvedDirectory) == url
    }

    package static func matches(_ predicate: NSPredicate, bundleIdentifier: String?, displayName: String? = nil, bundle: URL? = nil) -> Bool {
        bundleIdentifier.map { identifier in
            predicate.evaluate(
                with: [NSMetadataItemCFBundleIdentifierKey: identifier, NSMetadataItemDisplayNameKey: displayName, NSMetadataItemFSNameKey: bundle?.lastPathComponent].compactMapValues(\.self)
            )
        } == true
    }

    static func resolvedBundle(_ url: URL) throws(DomainError<ApplicationReason>) -> URL {
        let resolved = try resolveAlias(at: url)
        return resolvedDirectory(resolved)
    }

    static func resolvedDirectory(_ url: URL) -> URL {
        URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory)
    }

    private static func loadBundleInfo(from bundle: URL, subject: String) throws(DomainError<ApplicationReason>) -> (Data?, BundleInfo?) {
        do {
            let plist = try bundle.ifPresent { try Data(contentsOf: bundle.appending(components: "Contents", "Info.plist")) }
            let decoded = try plist.map { data in try PropertyListDecoder().decode(BundleInfo.self, from: data) }
            return (plist, decoded)
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }

    private static func loadResources(from bundle: URL, subject: String) throws(DomainError<ApplicationReason>) -> Resources {
        do {
            let values = try bundle.resourceValues(forKeys: [.localizedNameKey, .applicationIsScriptableKey, .quarantinePropertiesKey])
            return Resources(
                name: values.localizedName,
                scriptable: values.applicationIsScriptable == true,
                quarantine: values.quarantineProperties.map(Quarantine.init),
            )
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }

    private static func resolveAlias(at url: URL) throws(DomainError<ApplicationReason>) -> URL {
        do {
            let isAlias = try url.ifPresent { try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true } == true
            return isAlias ? try URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) : url
        } catch {
            throw DomainError<ApplicationReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }
}
