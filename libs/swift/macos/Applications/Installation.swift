internal import Algorithms
public import AppKit
internal import Concurrency
internal import CoreFoundation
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
        public let documentTypes: [DocumentType]?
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
    private let selection: [Evidence]
    private let strings: Evidence?
    private let resources: [Evidence]

    public init(at url: URL) throws(ApplicationError) { try self.init(resolvedDirectory: Self.resolvedBundle(url)) }

    package static func read(at url: URL) async throws(ApplicationError) -> Self { try await blocking { () throws(ApplicationError) in try Self(at: url) } }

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
            try ApplicationError.require(next.inputs.allSatisfy { !$0.isKnown || $0.isCurrent } && next.hasCurrentStrings, .absent)
            self = next
        }
    }

    private init?(reading bundle: URL) throws(ApplicationError) {
        let contents = bundle.appending(component: "Contents", directoryHint: .isDirectory)
        let wrapper = bundle.appending(component: "WrappedBundle", directoryHint: .notDirectory)
        let outer = try Evidence(required: bundle)
        let link = try Evidence(required: wrapper, followingLinks: false)
        let wrapped = try Evidence(required: wrapper.appending(component: "Info.plist", directoryHint: .notDirectory))
        let isWrapped = wrapped.status != nil
        let owner = isWrapped ? Self.resolvedDirectory(wrapper) : bundle
        let selected = try isWrapped ? wrapped : Evidence(required: contents.appending(component: "Info.plist", directoryHint: .notDirectory))
        selection = try [outer, link, wrapped, isWrapped ? Evidence(required: owner) : selected]
        let plist: Data
        switch try ApplicationError.catching(selected.file.contents(), as: ApplicationError.file) {
        case let bytes?: plist = bytes
        case nil where selected.status != nil: return nil
        case nil: throw .absent
        }
        let declaration = try ApplicationError.catching { try PropertyListDecoder().decode(Declaration.self, from: plist) }
        let directory = Evidence(isWrapped ? owner : contents.appending(component: "Resources"))
        strings = Self.strings(in: owner).map { Evidence($0) }
        let localized = (try? strings?.file.contents()).flatMap { data in try? PropertyListDecoder().decode([String: String].self, from: data) } ?? [:]
        let (displayName, bundleName) = ("CFBundleDisplayName", kCFBundleNameKey as String)
        let folder = isWrapped ? owner : contents.appending(component: "MacOS", directoryHint: .isDirectory)
        let declared = declaration.executableName.map { name in folder.appending(path: name, directoryHint: .notDirectory) }
        let primary = declared.map { Evidence($0) }
        let alternate = primary?.status?.type == .regular ? nil : declaration.executableName.flatMap { name in Bundle(url: owner)?.url(forAuxiliaryExecutable: name)?.absoluteURL }
        let programs = [primary, alternate.flatMap { file in file == declared ? nil : Evidence(file) }].compactMap(\.self)
        identifier = try ApplicationError.require(declaration.identifier, or: .absent)
        url = bundle
        let names = [localized[displayName], declaration.displayName, localized[bundleName], declaration.info.bundleName]
        name = names.lazy.compactMap(\.self).first { !$0.isEmpty } ?? bundle.deletingPathExtension().lastPathComponent
        executable = programs.first { program in program.status?.type == .regular }?.file
        architectures = executable.flatMap { file in CFBundleCopyExecutableArchitecturesForURL(file as CFURL) as? [NSNumber] }.map { slices in Set(slices.map(\.int32Value)) }
        resources = [directory] + programs
        (self.declaration, self.plist, self.owner) = (declaration, plist, owner)
    }

    public var activationPolicy: NSApplication.ActivationPolicy { declaration.activationPolicy }
    var scriptingDefinitionIsDynamic: Bool { declaration.isDynamic }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Info, Value>) -> Value { declaration.info[keyPath: keyPath] }

    // --- [BUNDLE]

    private static func strings(in owner: URL) -> URL? { resource("InfoPlist", ofType: "strings", in: owner) }
    private var hasCurrentStrings: Bool { Self.strings(in: owner) == strings?.file }
    private var inputs: some Sequence<Evidence> { chain(chain(selection, resources), [strings].compactMap(\.self)) }
    var isCurrent: Bool { inputs.allSatisfy(\.isCurrent) && hasCurrentStrings }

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

    public func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(ApplicationError) -> Value? {
        try ApplicationError.catching { try PropertyListDecoder().decode(KeyedValue<Value>.self, from: plist, configuration: StringCodingKey(stringValue: key)).value }
    }

    func isNamed(_ text: String) -> Bool { [name, url.lastPathComponent].contains { title in title.localizedStandardContains(text) } }

    static func resolvedBundle(_ url: URL) throws(ApplicationError) -> URL {
        try ApplicationError.catching {
            let isAlias = try FileError.ifPresent(url) { try url.currentResourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true }
            return try resolvedDirectory(isAlias == true ? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) : url)
        }
    }

    static func resolvedDirectory(_ url: URL) -> URL { URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory) }

    private static func resource(_ name: String, ofType type: String?, in owner: URL) -> URL? {
        (CFBundleCopyResourceURLInDirectory(owner as CFURL, name as CFString, type as CFString?, nil) as URL?)?.absoluteURL
    }

    // --- [METADATA]

    public var quarantine: Quarantine? { try? Quarantine(of: url) }
    public var isScriptable: Bool { get throws(ApplicationError) { try scriptability == true } }
    public var appIntents: [AppIntent] { get throws(ApplicationError) { try Bundle(url: owner).map(AppIntent.declared(by:)) ?? [] } }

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
        try inputs.lazy.filter(\.isKnown).forEach { input throws(ApplicationError) in try ApplicationError.require(Evidence(required: input.file, followingLinks: input.followsLinks) == input, .absent)
        }
        try ApplicationError.require(hasCurrentStrings, .absent)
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
        activationPolicy = try policies.map { entry throws(any Error) in (policy: entry.policy, set: try flag(entry.key) == true) }.first(where: \.set)?.policy ?? .regular
        (identifier, displayName, executableName) = try (text(kCFBundleIdentifierKey as String), text("CFBundleDisplayName"), text(kCFBundleExecutableKey as String))
        (definitionFile, isDynamic) = try (text("OSAScriptingDefinition"), flag("OSAScriptingDefinitionIsDynamic") == true)
        info = try Installation.Info(
            bundleName: text(kCFBundleNameKey as String), version: text("CFBundleShortVersionString"), build: text(kCFBundleVersionKey as String), documentTypes: documentTypes,
            urlSchemes: entries("CFBundleURLTypes").map { found in Array(found.flatMap { entry in entry.schemes ?? [] }.uniqued()) }, multipleInstancesProhibited: flag("LSMultipleInstancesProhibited")
        )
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

private struct Flag: Decodable {
    let value: Bool

    init(from decoder: any Decoder) throws(any Error) {
        let container = try decoder.singleValueContainer()
        value = try container.decodeIfMatching(Bool.self) ?? container.decodeIfMatching(Double.self).map { number in number != 0 } ?? NSString(string: container.decode(String.self)).boolValue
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

    var isCurrent: Bool { isKnown && Self(file, followingLinks: followsLinks) == self }
}

private struct KeyedValue<Value: Decodable>: DecodableWithConfiguration {
    let value: Value?

    init(from decoder: any Decoder, configuration key: StringCodingKey) throws(any Error) { value = try decoder.container(keyedBy: StringCodingKey.self).decodeIfPresent(Value.self, forKey: key) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    func currentResourceValues(forKeys keys: Set<URLResourceKey>) throws(any Error) -> URLResourceValues {
        var file = self
        keys.forEach { key in file.removeCachedResourceValue(forKey: key) }
        return try file.resourceValues(forKeys: keys)
    }
}
