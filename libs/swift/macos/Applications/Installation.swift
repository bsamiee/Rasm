import Algorithms
package import AppKit
import AsyncAlgorithms
import CasePathsCore
import Encoding
import Errors
import Files
package import Foundation
import OrderedCollections
package import Trust
import UniformTypeIdentifiers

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
            let specification = InfoKey(kUTTypeTagSpecificationKey)
            let tags: KeyedDecodingContainer<InfoKey>? = try declaration.contains(specification) ? declaration.nestedContainer(keyedBy: InfoKey.self, forKey: specification) : nil
            identifier = try declaration.decode(String.self, forKey: InfoKey(kUTTypeIdentifierKey))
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
        typeDeclarations = try [kUTExportedTypeDeclarationsKey, kUTImportedTypeDeclarationsKey].flatMap { key throws -> [TypeDeclaration] in
            try info.decodeIfPresent([TypeDeclaration].self, forKey: InfoKey(key)) ?? []
        }
        multipleInstancesProhibited = try info.decodeIfPresent(InfoFlag.self, forKey: "LSMultipleInstancesProhibited")
    }
}

private struct ActionsData: Decodable {
    struct LocalizedString: Decodable {
        let key: String
        let table: String?
        let defaultValue: String?
    }

    struct Action: Decodable {
        let identifier: String
        let title: LocalizedString?
        let openAppWhenRun: Bool
        let parameters: [Installation.AppIntent.Parameter]
    }

    let actions: [String: Action]
}

private struct PackageData: Decodable {
    let includes: [String]
}

package struct Installation: Encodable, Hashable, Sendable {
    package struct DocumentType: Encodable, Hashable, Sendable {
        package let role: String?
        package let extensions: [String]
    }

    package struct AppIntent: Encodable, Hashable, Sendable {
        package struct Parameter: Codable, Hashable, Sendable {
            package let name: String
            package let isOptional: Bool
        }

        package let identifier: String
        package let title: String?
        package let openAppWhenRun: Bool
        package let parameters: [Parameter]
    }

    package struct Listing: Encodable, Equatable, Sendable {
        package let installations: [Installation]
        package let unreadable: [ApplicationError]

        package init(installations: [Installation], unreadable: [ApplicationError]) {
            (self.installations, self.unreadable) = (installations, unreadable)
        }
    }

    private struct Resources: Hashable, Sendable {
        let name: String?
        let scriptable: Bool
        let quarantine: Quarantine?
    }

    private struct ModificationStamp: Equatable, Sendable {
        let directory: Date
        let plist: Date
    }

    private struct Held: Sendable {
        let modified: ModificationStamp?
        let read: Result<Installation, ApplicationError>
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
    private let resources: Result<Resources, ApplicationError>
    private let intents: Result<[AppIntent], ApplicationError>

    package var name: String { resources[case: \.success]?.name ?? url.deletingPathExtension().lastPathComponent }
    package var quarantine: Quarantine? { resources[case: \.success]?.quarantine }
    package var scriptable: Bool { get throws(ApplicationError) { try resources.get().scriptable } }
    package var appIntents: [AppIntent] { get throws(ApplicationError) { try intents.get() } }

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

    package func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(ApplicationError) -> Value? {
        try Result {
            guard let root = try unsafe PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any], let raw = root[key] else {
                return Value?.none
            }
            let encoded = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
            return try PropertyListDecoder().decode(Value.self, from: encoded)
        }
        .mapError { error in ApplicationError(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError)) }
        .get()
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let unread: [ApplicationError] = [resources[case: \.failure], intents[case: \.failure]].compactMap(\.self)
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
    // --- [INITIALIZATION]

    package init(at url: URL) throws(ApplicationError) {
        try self.init(resolvedDirectory: Self.resolvedBundle(url))
    }

    private init(resolvedDirectory bundle: URL) throws(ApplicationError) {
        let path = bundle.path(percentEncoded: false)
        let (rawPlist, info) = try Result {
            let plist = try bundle.ifPresent { try Data(contentsOf: bundle.appending(components: "Contents", "Info.plist")) }
            let decoded = try plist.map { data in try PropertyListDecoder().decode(BundleInfo.self, from: data) }
            return (plist, decoded)
        }
        .mapError { error in ApplicationError(subject: path, reason: .foundation(error as NSError)) }
        .get()
        guard let rawPlist, let info, let identifier = info.identifier else {
            throw ApplicationError(subject: "bundle identifier of \(path)", reason: .absent)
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
        let resources: Result<Resources, ApplicationError> = Result { () throws(ApplicationError) in
            let values = try Result {
                try bundle.resourceValues(forKeys: [.localizedNameKey, .applicationIsScriptableKey, .quarantinePropertiesKey])
            }
            .mapError { error in ApplicationError(subject: path, reason: .foundation(error as NSError)) }
            .get()
            return Resources(
                name: values.localizedName,
                scriptable: values.applicationIsScriptable == true,
                quarantine: values.quarantineProperties.map(Quarantine.init),
            )
        }
        let application = Bundle(url: bundle)
        let intents: Result<[AppIntent], ApplicationError> = Result { () throws(ApplicationError) in try AppIntent.declared(by: application) }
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

    package init(at url: URL, matching predicate: NSPredicate) throws(ApplicationError) {
        try self.init(at: url)
        guard Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: self.url) else {
            throw ApplicationError(subject: name, reason: .outsideScope)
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

    private static func resolvedBundle(_ url: URL) throws(ApplicationError) -> URL {
        let resolved = try Result {
            let isAlias = try url.ifPresent { try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true } == true
            return isAlias ? try URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) : url
        }
        .mapError { error in ApplicationError(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError)) }
        .get()
        return resolvedDirectory(resolved)
    }

    static func resolvedDirectory(_ url: URL) -> URL {
        URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory)
    }

    // --- [DISCOVERY]

    @MainActor
    package static func search(_ predicate: NSPredicate, in directories: [URL]) -> some AsyncSequence<Listing, Never> & Sendable {
        let (listings, continuation) = AsyncStream<Listing>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (changes, changed) = AsyncStream<ApplicationError?>.makeStream()
        let edits = Task {
            defer { changed.finish() }
            let notices = FileEvent.events(of: directories).filter { delivery in
                switch delivery {
                    case .success(.events(let batch, _)):
                        batch.contains { event in
                            let moved: Bool = event.flags.contains(.itemIsDir) && !event.flags.isDisjoint(with: [.itemCreated, .itemRemoved, .itemRenamed])
                            let plist: Bool = event.url.pathComponents.suffix(2).elementsEqual(["Contents", "Info.plist"])
                            return event.mustScanSubDirs || plist || moved && directories.contains(event.url.deletingLastPathComponent())
                        }
                    case .success(.fresh), .success(.resumed): false
                    case .failure: true
                }
            }
            for await batch in notices { changed.yield(batch[case: \.failure].map { failure in ApplicationError(subject: failure.subject, reason: .file(failure)) }) }
        }
        let following = Task { @MainActor in
            defer { continuation.finish() }
            let applications = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
            let query = NSMetadataQuery()
            query.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [applications, metadataQueryPredicate(for: predicate, within: applications)])
            query.searchScopes = directories
            query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemDisplayNameKey, ascending: true)]
            query.operationQueue = .main
            var gathered = NotificationCenter.default.messages(of: query, for: .didFinishGathering, bufferSize: 1).makeAsyncIterator()
            guard query.start() else { return }
            defer { query.stop() }
            guard await gathered.next(isolation: #isolation) != nil else { return }
            let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { _, change in
                if [change.oldValue, change.newValue].compactMap(\.self).joined().contains(where: { application in application.activationPolicy == .regular }) { changed.yield(nil) }
            }
            defer { observation.invalidate() }
            let updates = merge(NotificationCenter.default.messages(of: query, for: DidUpdateMessage.self, bufferSize: 1).map { _ in ApplicationError?.none }, changes)
            var (held, watchFailures): ([URL: Held], [ApplicationError]) = ([:], [])
            for await update in chain([ApplicationError?.none].async, updates) {
                watchFailures += [update].compactMap(\.self)
                query.disableUpdates()
                let indexed = (0..<query.resultCount).map { index -> Result<URL, ApplicationError> in
                    let item = query.result(at: index) as? NSMetadataItem
                    let path: String? = item?.value(forAttribute: NSMetadataItemPathKey) as? String
                    let name: String? = item?.value(forAttribute: NSMetadataItemDisplayNameKey) as? String
                    let subject: String = name.map { name in "Spotlight path of \(name)" } ?? "Spotlight item path"
                    return path.map { path in .success(URL(filePath: path, directoryHint: .isDirectory)) } ?? .failure(ApplicationError(subject: subject, reason: .absent))
                }
                query.enableUpdates()
                let bundles: [URL] = indexed.compactMap { result in result[case: \.success] }
                let running: [URL] =
                    NSWorkspace.shared.runningApplications
                    .filter { application in
                        application.activationPolicy == .regular
                            && matches(predicate, bundleIdentifier: application.bundleIdentifier, displayName: application.localizedName, bundle: application.bundleURL)
                    }
                    .compactMap(\.bundleURL)
                let (listing, reads) = await read(bundles + running, reusing: held)
                held = reads
                let matched: [Self] = listing.installations.filter { installation in
                    matches(predicate, bundleIdentifier: installation.identifier, displayName: installation.name, bundle: installation.url)
                }
                continuation.yield(Listing(installations: matched, unreadable: watchFailures + indexed.compactMap { result in result[case: \.failure] } + listing.unreadable))
            }
        }
        continuation.onTermination = { _ in
            following.cancel()
            edits.cancel()
        }
        return listings.removeDuplicates()
    }

    package static func opening(_ document: URL, matching predicate: NSPredicate = NSPredicate(value: true)) async throws(ApplicationError) -> Listing {
        let subject = document.isFileURL ? document.path(percentEncoded: false) : document.absoluteString
        if document.isFileURL {
            _ = try Result { try document.checkResourceIsReachable() }
                .mapError { error in ApplicationError(subject: subject, reason: .foundation(error as NSError)) }
                .get()
        }
        let candidates = [NSWorkspace.shared.urlForApplication(toOpen: document)].compactMap(\.self) + NSWorkspace.shared.urlsForApplications(toOpen: document)
        let (listing, _) = await read(candidates)
        let matched = listing.installations.filter { installation in matches(predicate, bundleIdentifier: installation.identifier, displayName: installation.name, bundle: installation.url) }
        guard !matched.isEmpty else {
            throw ApplicationError(
                subject: subject,
                reason: .unmatched(SearchError(subject: "application opening \(subject)", query: nil, candidates: listing.installations.map(\.name))),
            )
        }
        return Listing(installations: matched, unreadable: listing.unreadable)
    }

    @concurrent
    private static func read(_ candidates: [URL], reusing held: [URL: Held] = [:]) async -> (listing: Listing, held: [URL: Held]) {
        let resolved = candidates.uniqued().map { candidate in
            Result { () throws(ApplicationError) in try resolvedBundle(candidate) }
        }
        let bundles = Array(resolved.compactMap { $0[case: \.success] }.uniqued())
        let reads = await withTaskGroup(of: (URL, Held?).self) { group in
            for url in bundles {
                let kept = held[url]
                group.addTask {
                    let plist = url.appending(components: "Contents", "Info.plist")
                    let stamp: Result<ModificationStamp??, any Error> = Result {
                        try url.ifPresent {
                            let attributes = try url.resourceValues(forKeys: [.attributeModificationDateKey]).attributeModificationDate
                            let contents = try plist.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                            return attributes.flatMap { directory in contents.map { plist in ModificationStamp(directory: directory, plist: plist) } }
                        }
                    }
                    let entry: Held? =
                        switch (stamp, kept) {
                            case (.success(nil), _):
                                nil
                            case (.success(.some(let stamp?)), let kept?) where kept.modified == stamp:
                                kept
                            case (.success(.some(let stamp)), _):
                                Held(modified: stamp, read: Result { () throws(ApplicationError) in try Self(resolvedDirectory: url) })
                            case (.failure(let error), _):
                                Held(modified: nil, read: .failure(ApplicationError(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))))
                        }
                    return (url, entry)
                }
            }
            return Dictionary(uniqueKeysWithValues: await Array(group).compactMap { url, entry in entry.map { entry in (url, entry) } })
        }
        let ordered: [Result<Self, ApplicationError>] = bundles.compactMap { url in reads[url]?.read }
        let unreadable: [ApplicationError] = resolved.compactMap { $0[case: \.failure] } + ordered.compactMap { $0[case: \.failure] }
        return (Listing(installations: ordered.compactMap { $0[case: \.success] }, unreadable: unreadable), reads)
    }

    private static func metadataQueryPredicate(for predicate: NSPredicate, within candidates: NSPredicate, negated: Bool = false) -> NSPredicate {
        let compound = predicate as? NSCompoundPredicate
        let inner: Bool = negated != (compound?.compoundPredicateType == .not)
        let subpredicates = (compound?.subpredicates ?? []).compactMap { subpredicate in (subpredicate as? NSPredicate).map { metadataQueryPredicate(for: $0, within: candidates, negated: inner) } }
        let queried: Bool =
            (predicate as? NSComparisonPredicate).map { comparison in
                let right: NSExpression = comparison.rightExpression
                let constant: Any? = right.expressionType == .constantValue ? right.constantValue : nil
                let operands: Bool = [.keyPath, .anyKey].contains(comparison.leftExpression.expressionType) && (constant is String || constant is NSNumber || constant is Date)
                return operands && ![.matches, .customSelector, .between, .in].contains(comparison.predicateOperatorType)
            } ?? false
        return switch (compound?.compoundPredicateType, subpredicates.first, subpredicates.count) {
            case (.not, let subpredicate?, _): NSCompoundPredicate(notPredicateWithSubpredicate: subpredicate)
            case (.and, _, 0): candidates
            case (.or, _, 0): NSCompoundPredicate(notPredicateWithSubpredicate: candidates)
            case (_?, let subpredicate?, 1): subpredicate
            case (let type?, _, _): NSCompoundPredicate(type: type, subpredicates: subpredicates)
            case (nil, _, _) where predicate == NSPredicate(value: true): candidates
            case (nil, _, _) where predicate == NSPredicate(value: false): NSCompoundPredicate(notPredicateWithSubpredicate: candidates)
            case (nil, _, _) where queried: predicate
            case (nil, _, _): negated ? NSCompoundPredicate(notPredicateWithSubpredicate: candidates) : candidates
        }
    }
}

private struct DidUpdateMessage: NotificationCenter.AsyncMessage {
    typealias Subject = NSMetadataQuery

    static var name: Notification.Name { .NSMetadataQueryDidUpdate }

    static func makeMessage(_: Notification) -> Self? { Self() }
}

extension Installation.AppIntent {
    fileprivate static func declared(by application: Bundle?) throws(ApplicationError) -> [Self] {
        guard let application else { return [] }
        let url = application.bundleURL
        let folders = [application.builtInPlugInsURL, url.appending(components: "Contents", "Extensions", directoryHint: .isDirectory)].compactMap(\.self)
        let frameworks = [application.privateFrameworksURL, application.sharedFrameworksURL].compactMap(\.self)
        let extensions = try Result {
            let entries: [URL] = try folders.flatMap { folder throws -> [URL] in
                try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
            }
            return try entries.filter { entry throws -> Bool in try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationExtension) == true }
        }
        .mapError { error in ApplicationError(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError)) }
        .get()
        let initial = OrderedSet([application] + extensions.compactMap(Bundle.init(url:)))
        let batches = sequence(state: (pending: initial, next: initial.startIndex)) { state -> Result<[Self], ApplicationError>? in
            guard state.next < state.pending.endIndex else { return nil }
            let owner = state.pending[state.next]
            state.next += 1
            guard let metadata = owner.resourceURL?.appending(component: "Metadata.appintents", directoryHint: .isDirectory) else { return .success([]) }
            let read: Result<(actions: ActionsData?, package: PackageData?), any Error> = Result {
                (
                    try metadata.ifPresent { try Data(contentsOf: metadata.appending(component: "extract.actionsdata")) }.map { data in try JSONDecoder().decode(ActionsData.self, from: data) },
                    try metadata.ifPresent { try Data(contentsOf: metadata.appending(component: "extract.packagedata")) }.map { data in try JSONDecoder().decode(PackageData.self, from: data) },
                )
            }
            switch read {
                case .failure(let error):
                    return .failure(ApplicationError(subject: metadata.path(percentEncoded: false), reason: .foundation(error as NSError)))
                case .success((let actions, let package)):
                    let modules: [Substring] = (package?.includes ?? []).compactMap { include in
                        let length: Substring = include.prefix(while: \.isNumber)
                        return Int(length).map { count in include.dropFirst(length.count).prefix(count) }
                    }
                    let included: [Bundle] = modules.compactMap { module in
                        frameworks.lazy.compactMap { folder in Bundle(url: folder.appending(component: module).appendingPathExtension(for: .framework)) }.first
                    }
                    state.pending.append(contentsOf: included)
                    let sortedActions = actions?.actions.values.sorted(using: KeyPathComparator(\.identifier)) ?? []
                    let intents: [Self] = sortedActions.map { action in
                        Self(
                            identifier: action.identifier,
                            title: action.title.map { title in owner.localizedString(forKey: title.key, value: title.defaultValue, table: title.table) },
                            openAppWhenRun: action.openAppWhenRun,
                            parameters: action.parameters,
                        )
                    }
                    return .success(intents)
            }
        }
        return OrderedSet(try batches.map { batch throws(ApplicationError) in try batch.get() }.flatMap(\.self)).elements
    }
}
