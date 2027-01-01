internal import Algorithms
public import AppKit
internal import Concurrency
internal import CoreFoundation
internal import CoreServices.LaunchServices
internal import Encoding
internal import Files
public import Foundation
internal import OrderedCollections
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct Installation: Encodable, Hashable, Sendable {
    public struct DocumentType: Encodable, Hashable, Sendable {
        public let role: String?
        public let extensions: [String]
    }

    public struct Info: Encodable, Hashable, Sendable {
        public let bundleName: String?
        public let version: String?
        public let build: String?
        public let category: String?
        public let minimumSystemVersion: String?
        public let developmentRegion: String?
        public let documentTypes: [DocumentType]?
        public let contentTypes: [String]?
        public let urlSchemes: [String]?
        public let multipleInstancesProhibited: Bool?
    }

    public struct Metadata: Encodable, Sendable {
        public let installation: Installation
        public let scriptable: Result<Bool?, ApplicationError>
        public let quarantine: Result<Quarantine?, ApplicationError>
        public let appIntents: Result<[AppIntent], ApplicationError>?

        public func encode(to encoder: any Encoder) throws(any Error) {
            try installation.encode(to: encoder)
            let unreadable = [scriptable.failure, quarantine.failure, appIntents?.failure].compactMap(\.self)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encodeIfPresent(scriptable.success.flatMap(\.self), forKey: .scriptable)
            try fields.encodeIfPresent(quarantine.success.flatMap(\.self), forKey: .quarantine)
            try fields.encodeIfPresent(appIntents?.success, forKey: .appIntents)
            try fields.encodeIfPresent(unreadable.isEmpty ? nil : unreadable, forKey: .unreadable)
        }
    }

    struct StringTable: Equatable, Sendable {
        fileprivate let catalog: URL?
        fileprivate let file: URL?
        private let languages: [String]

        init(_ name: String = "InfoPlist", in owner: URL, preferences: @autoclosure () -> [String]) {
            catalog = Installation.resource(name, ofType: "loctable", in: owner)
            let resource = Installation.resource(name, ofType: "strings", in: owner)
            let folder = resource?.deletingLastPathComponent()
            let localized = folder?.pathExtension == "lproj"
            let choices = catalog == nil && !localized ? [] : preferences()
            languages = choices
            let available = localized ? CFBundleCopyLocalizationsForURL(owner as CFURL) as? [String] : nil
            file =
                available.flatMap { locales in
                    Self.matches(in: locales, for: choices).firstNonNil { locale in
                        locale == folder?.deletingPathExtension().lastPathComponent ? resource : Installation.resource(name, ofType: "strings", in: owner, subdirectory: locale + ".lproj")
                    }
                } ?? resource
        }

        private static func matches(in languages: [String], for choices: [String]) -> [String] {
            let matches = choices.map(Locale.canonicalLanguageIdentifier(from:)).uniqued().flatMap { preferred in
                let requested = Locale.Language(identifier: preferred)
                return Bundle.preferredLocalizations(from: languages, forPreferences: [preferred]).filter { name in
                    let candidate = Locale.Language(identifier: name)
                    return candidate.languageCode != nil && candidate.languageCode == requested.languageCode && candidate.script == requested.script
                }
            }
            return OrderedSet(matches).elements
        }

        func lookup(developmentRegion: @autoclosure @escaping () -> String?) -> (String) throws(ApplicationError) -> String? {
            func read(_ url: URL?) -> Result<NSDictionary?, ApplicationError> {
                Result { () throws(FileError) in try url.flatMap { file throws(FileError) in try FileError.ifPresent(file) { try NSDictionary(contentsOf: file, error: ()) } } }.mapError(
                    ApplicationError.file)
            }
            let localized = read(catalog)
            let entries = localized.success.flatMap(\.self)
            let locales = entries?.allKeys.compactMap { $0 as? String }.sorted() ?? []
            let preferred = locales.isEmpty ? [] : Self.matches(in: locales, for: languages)
            func table(_ locale: String) -> NSDictionary? { entries?[locale] as? NSDictionary }
            let translations = preferred.compactMap(table)
            lazy var fallback = locales.isEmpty ? [] : developmentRegion().map { region in Self.matches(in: locales, for: [region]).filter { !preferred.contains($0) }.compactMap(table) } ?? []
            lazy var strings = read(file)
            return { key throws(ApplicationError) in
                func value(in table: NSDictionary) -> String? {
                    switch table[key] {
                    case let text as String: return text
                    case let variations as NSDictionary:
                        let devices = variations["NSStringDeviceSpecificRuleType"] as? NSDictionary
                        return devices?["mac"] as? String ?? devices?["other"] as? String
                    default: return nil
                    }
                }
                let text = translations.firstNonNil(value(in:)) ?? fallback.firstNonNil(value(in:)) ?? strings.success?.flatMap(value(in:))
                try (text == nil ? localized.failure ?? strings.failure : nil)?.raise()
                return text
            }
        }
    }

    private enum CodingKeys: CodingKey {
        case url
        case executable
        case identifier
        case name
        case activationPolicy
        case scriptable
        case quarantine
        case appIntents
        case unreadable
    }

    public let url: URL
    public let identifier: String
    public let name: String
    public let executable: URL?
    public let architectures: Set<Int32>?

    private let declaration: Declaration
    private let plist: Data
    private let owner: URL
    let contents: URL
    private let strings: StringTable
    private let inputs: [Evidence]

    public init(at url: URL) throws(ApplicationError) { try self.init(resolvedDirectory: Self.resolvedBundle(url)) }

    public init?(bundleIdentifier: String) throws(ApplicationError) {
        switch NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
        case let url?: try self.init(at: url)
        case nil: return nil
        }
    }

    init(resolvedDirectory bundle: URL) throws(ApplicationError) {
        switch try Self(reading: bundle) {
        case let first? where first.isCurrent: self = first
        default:
            let next = try ApplicationError.require(Self(reading: bundle), or: .absent)
            try next.requireSelection()
            self = next
        }
    }

    private init?(reading bundle: URL) throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        let wrapper = bundle.appending(component: "WrappedBundle", directoryHint: .notDirectory)
        let outer = try Evidence(required: bundle)
        let link = try Evidence(required: wrapper, followingLinks: false)
        let wrapped: Evidence? = try link.status == nil ? nil : Evidence(required: wrapper.appending(component: "Info.plist", directoryHint: .notDirectory))
        let directory = bundle.appending(component: "Contents", directoryHint: .isDirectory)
        let (selected, flat, alternative): (Evidence, URL?, Evidence?) =
            switch wrapped {
            case let candidate? where candidate.status != nil: (candidate, Self.resolvedDirectory(wrapper), nil)
            default: (try Evidence(required: directory.appending(component: "Info.plist", directoryHint: .notDirectory)), nil, wrapped)
            }
        let plist: Data
        switch try ApplicationError.catching(selected.file.contents(), as: ApplicationError.file) {
        case let bytes?: plist = bytes
        case nil where selected.status != nil: return nil
        case nil: throw .absent
        }
        let declaration = try ApplicationError.catching { try PropertyListDecoder().decode(Declaration.self, from: plist) }
        let identifier = try ApplicationError.require(declaration.identifier, or: .absent)
        let owner = flat ?? bundle
        let contents = flat ?? directory
        let resources = try flat.map { root throws(ApplicationError) in try Evidence(required: root) } ?? Evidence(contents.appending(component: "Resources", directoryHint: .isDirectory))
        let strings = StringTable(in: owner, preferences: Self.preferredLanguages(for: identifier))
        let catalog = strings.catalog.map { Evidence($0) }
        let table = strings.file.map { Evidence($0) }
        let localized = strings.lookup(developmentRegion: declaration.info.developmentRegion)
        let primary = declaration.executableName.map { name in
            let folder = flat ?? contents.appending(component: "MacOS", directoryHint: .isDirectory)
            return Evidence(folder.appending(path: name, directoryHint: .notDirectory))
        }
        let alternate = primary?.status?.type == .regular ? nil : declaration.executableName.flatMap { name in Bundle(url: owner)?.url(forAuxiliaryExecutable: name)?.absoluteURL }
        let fallback = alternate.flatMap { file in file == primary?.file ? nil : Evidence(file) }
        (url, self.owner, self.contents, self.identifier) = (bundle, owner, contents, identifier)
        let names = [("CFBundleDisplayName", declaration.displayName), (kCFBundleNameKey as String, declaration.info.bundleName)]
        name = try ApplicationError.catching {
            try names.firstNonNil { key, value in [try localized(key), value].compacted().first { !$0.isEmpty } } ?? bundle.deletingPathExtension().lastPathComponent
        }
        executable = [primary, fallback].firstNonNil { program in program?.status?.type == .regular ? program?.file : nil }
        architectures = executable.flatMap { file in CFBundleCopyExecutableArchitecturesForURL(file as CFURL) as? [NSNumber] }.map { slices in Set(slices.map(\.int32Value)) }
        inputs = [outer, link, alternative, selected, resources, primary, fallback, catalog, table].compactMap(\.self)
        (self.declaration, self.plist, self.strings) = (declaration, plist, strings)
    }

    public var activationPolicy: NSApplication.ActivationPolicy { declaration.activationPolicy }
    var scriptingDefinitionIsDynamic: Bool { declaration.isDynamic }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Info, Value>) -> Value { declaration.info[keyPath: keyPath] }

    // --- [BUNDLE]

    public static func read(at url: URL) async throws(ApplicationError) -> Self { try await blocking { () throws(ApplicationError) in try Self(at: url) } }

    public static func read(bundleIdentifier: String) async throws(ApplicationError) -> Self? { try await blocking { () throws(ApplicationError) in try Self(bundleIdentifier: bundleIdentifier) } }

    static func preferredLanguages(for identifier: String) -> [String] {
        let languages = CFPreferencesCopyAppValue("AppleLanguages" as CFString, identifier as CFString) as? [String]
        return languages.flatMap { $0.isEmpty ? nil : $0 } ?? Locale.preferredLocales.map { $0.identifier(.bcp47) }
    }

    var isCurrent: Bool { inputs.allSatisfy(\.isKnown) && ApplicationError.failure(of: requireSelection) == nil }

    func canReuse(after changes: Set<FilePath>) -> Bool {
        inputs.allSatisfy { input in
            input.isKnown && (changes.isEmpty || FilePath(input.file).map { path in !changes.contains { change in path.starts(with: change) || change.starts(with: path) } } == true)
        }
    }

    var definitionFiles: [URL] {
        let declared = declaration.definitionFile.map { name in URL(filePath: name).pathExtension.isEmpty ? name + ".sdef" : name }
        let named = declaration.executableName.map { $0 + ".sdef" }
        return Array([declared, named].compactMap(\.self).uniqued().compactMap { name in Self.resource(name, ofType: nil, in: owner) }.uniqued())
    }

    public func runs(_ instance: NSRunningApplication) -> Bool { !instance.isTerminated && instance.bundleIdentifier == identifier && instance.bundleURL.map(Self.resolvedDirectory) == url }

    public func infoPlistValue<Value: Decodable>(_ type: Value.Type, forKey key: String) throws(ApplicationError) -> Value? {
        try ApplicationError.catching { try PropertyListDecoder().decode(from: plist) { try $0.container(keyedBy: StringCodingKey.self).decodeIfPresent(type, forKey: .init(stringValue: key)) } }
    }

    func isNamed(_ text: String) -> Bool { [name, url.lastPathComponent].contains { title in title.localizedStandardContains(text) } }

    static func resolvedBundle(_ url: URL) throws(ApplicationError) -> URL {
        try ApplicationError.catching {
            let destination = try FileError.ifPresent { try URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) }
            return resolvedDirectory(destination ?? url)
        }
    }

    static func resolvedDirectory(_ url: URL) -> URL { URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory) }

    private static func resource(_ name: String, ofType type: String?, in owner: URL, subdirectory: String? = nil) -> URL? {
        (CFBundleCopyResourceURLInDirectory(owner as CFURL, name as CFString, type as CFString?, subdirectory as CFString?) as URL?)?.absoluteURL
    }

    // --- [METADATA]

    public var quarantine: Quarantine? { try? Quarantine(of: url) }
    public var isScriptable: Bool { get throws(ApplicationError) { try scriptability == true } }
    public var appIntents: [AppIntent] {
        get throws(ApplicationError) { try Bundle(url: owner).map { application throws(ApplicationError) in try AppIntent.declared(by: application, in: self) } ?? [] }
    }

    private var scriptability: Bool? {
        get throws(ApplicationError) { try ApplicationError.catching { try url.currentResourceValues(forKeys: [.applicationIsScriptableKey]).applicationIsScriptable } }
    }

    public func metadata(includingAppIntents: Bool = true) async throws(ApplicationError) -> Metadata {
        try await blocking { () throws(ApplicationError) in
            try requireSelection()
            let values = try? url.currentResourceValues(forKeys: [.applicationIsScriptableKey, .quarantinePropertiesKey])
            let metadata = Metadata(
                installation: self, scriptable: values.map { .success($0.applicationIsScriptable) } ?? Result { () throws(ApplicationError) in try scriptability },
                quarantine: values.map { .success($0.quarantineProperties.map(Quarantine.init)) } ?? Result { () throws(ApplicationError) in try Quarantine(of: url) },
                appIntents: includingAppIntents ? Result { () throws(ApplicationError) in try appIntents } : nil)
            try requireSelection()
            return metadata
        }
    }

    private func requireSelection() throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        let current = try ApplicationError.catching { try inputs.lazy.filter(\.isKnown).allSatisfy { input in try Evidence(required: input.file, followingLinks: input.followsLinks) == input } }
        try ApplicationError.require(current && StringTable(in: owner, preferences: Self.preferredLanguages(for: identifier)) == strings, .absent)
    }

    // --- [CONFORMANCES]

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(plist)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try declaration.info.encode(to: encoder)
        let policy: String =
            switch activationPolicy {
            case .regular: "regular"
            case .accessory: "accessory"
            case .prohibited: "prohibited"
            @unknown default: String(activationPolicy.rawValue)
            }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(url, forKey: .url)
        try fields.encodeIfPresent(executable, forKey: .executable)
        try fields.encode(identifier, forKey: .identifier)
        try fields.encode(name, forKey: .name)
        try fields.encode(policy, forKey: .activationPolicy)
    }
}

private struct Declaration: Decodable, Equatable, Sendable {
    let info: Installation.Info
    let identifier: String?
    let displayName: String?
    let executableName: String?
    let activationPolicy: NSApplication.ActivationPolicy
    let definitionFile: String?
    let isDynamic: Bool

    init(from decoder: any Decoder) throws(any Error) {
        let plist = try decoder.container(keyedBy: StringCodingKey.self)
        let text = { (key: String) throws(any Error) -> String? in try plist.decode(forKey: StringCodingKey(stringValue: key)) }
        func flag(_ key: StringCodingKey) throws(any Error) -> Bool? {
            let field = try plist.contains(key) && !plist.decodeNil(forKey: key) ? plist.superDecoder(forKey: key).singleValueContainer() : nil
            return try field.map { value in try value.decodeIfMatching(Bool.self) ?? value.decodeIfMatching(Double.self).map { $0 != 0 } ?? NSString(string: value.decode(String.self)).boolValue }
        }
        let entries = { (key: String) throws(any Error) -> [TypeEntry]? in try plist.decode(forKey: StringCodingKey(stringValue: key)) }
        let policies: [(key: StringCodingKey, policy: NSApplication.ActivationPolicy)] = [("LSBackgroundOnly", .prohibited), ("LSUIElement", .accessory)]
        let documents = try entries("CFBundleDocumentTypes")
        let claims = documents?.compactMap(\.contentTypes) ?? []
        let identifiers = claims.isEmpty ? nil : OrderedSet(claims.joined()).elements
        let keys = identifiers?.isEmpty == false ? [kUTExportedTypeDeclarationsKey, kUTImportedTypeDeclarationsKey] : []
        let declarations = try keys.compactMap { try entries($0 as String) }.joined()
        let declared = Dictionary(declarations.compactMap(\.declaration), uniquingKeysWith: +)
        let tags = Dictionary(uniqueKeysWithValues: (identifiers ?? []).map { content in (content, declared[content] ?? UTType(content)?.tags[.filenameExtension] ?? []) })
        let documentTypes = documents.map { found in
            OrderedDictionary(grouping: found, by: \.role).map { role, grouped in
                let extensions = grouped.flatMap { entry in (entry.extensions ?? []) + (entry.contentTypes ?? []).flatMap { tags[$0] ?? [] } }
                return Installation.DocumentType(role: role, extensions: OrderedSet(extensions.lazy.map { $0.lowercased() }).elements)
            }
        }
        activationPolicy = try policies.first { try flag($0.key) == true }?.policy ?? .regular
        (identifier, displayName, executableName) = try (text(kCFBundleIdentifierKey as String), text("CFBundleDisplayName"), text(kCFBundleExecutableKey as String))
        (definitionFile, isDynamic) = try (text("OSAScriptingDefinition"), flag("OSAScriptingDefinitionIsDynamic") == true)
        info = try Installation.Info(
            bundleName: text(kCFBundleNameKey as String), version: text("CFBundleShortVersionString"), build: text(kCFBundleVersionKey as String), category: text("LSApplicationCategoryType"),
            minimumSystemVersion: text("LSMinimumSystemVersion"), developmentRegion: text(kCFBundleDevelopmentRegionKey as String), documentTypes: documentTypes, contentTypes: identifiers,
            urlSchemes: entries("CFBundleURLTypes").map { OrderedSet($0.compactMap(\.schemes).joined()).elements }, multipleInstancesProhibited: flag("LSMultipleInstancesProhibited"))
    }
}

private struct TypeEntry: Decodable {
    let declaration: (String, [String])?
    let role: String?
    let extensions: [String]?
    let contentTypes: [String]?
    let schemes: [String]?

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: StringCodingKey.self)
        role = try fields.decode(forKey: "CFBundleTypeRole")
        extensions = try fields.decode(forKey: "CFBundleTypeExtensions")
        contentTypes = try fields.decode(forKey: "LSItemContentTypes")
        schemes = try fields.decode(forKey: "CFBundleURLSchemes")
        let specification = StringCodingKey(stringValue: kUTTypeTagSpecificationKey as String)
        let identifier: String? = try fields.decode(forKey: StringCodingKey(stringValue: kUTTypeIdentifierKey as String))
        let tags = try fields.contains(specification) ? fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: specification) : nil
        let values = try tags?.decodeIfPresent(OneOrMany<String>.self, forKey: StringCodingKey(stringValue: UTTagClass.filenameExtension.rawValue))?.elements
        declaration =
            switch (identifier, values) {
            case (let identifier?, let tags?) where !tags.isEmpty: (identifier, tags)
            default: nil
            }
    }
}

private struct Evidence: Equatable, Sendable {
    let file: URL
    let followsLinks: Bool
    private let reading: Result<Stat?, ApplicationError>
    var status: Stat? { reading.success.flatMap(\.self) }
    var isKnown: Bool { reading.failure == nil }

    init(required file: URL, followingLinks followsLinks: Bool = true) throws(ApplicationError) {
        self.init(file, followingLinks: followsLinks)
        try reading.failure?.raise()
    }

    init(_ file: URL, followingLinks followsLinks: Bool = true) {
        (self.file, self.followsLinks) = (file, followsLinks)
        reading = Result { () throws(FileError) in try file.status(followingLinks: followsLinks)?.contentVersion }.mapError(ApplicationError.file)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    func currentResourceValues(forKeys keys: Set<URLResourceKey>) throws(any Error) -> URLResourceValues {
        var file = self
        file.removeAllCachedResourceValues()
        return try file.resourceValues(forKeys: keys)
    }
}
