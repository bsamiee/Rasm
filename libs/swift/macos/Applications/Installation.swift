import Algorithms
package import AppKit
import AsyncAlgorithms
import CasePathsCore
import Encoding
package import Files
package import Foundation
import OrderedCollections
import Synchronization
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
        package let unreadable: [ApplicationsFailure]

        package init(installations: [Installation], unreadable: [ApplicationsFailure]) {
            (self.installations, self.unreadable) = (installations, unreadable)
        }
    }

    private struct Resources: Hashable, Sendable {
        let name: String?
        let scriptable: Bool
        let quarantine: Quarantine?
    }

    private struct Held: Sendable {
        let modified: [Date?]
        let read: Result<Installation, ApplicationsFailure>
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
    private let resources: Result<Resources, ApplicationsFailure>
    private let intents: Result<[AppIntent], ApplicationsFailure>

    package var name: String { resources[case: \.success]?.name ?? url.deletingPathExtension().lastPathComponent }
    package var quarantine: Quarantine? { resources[case: \.success]?.quarantine }
    package var scriptable: Bool { get throws(ApplicationsFailure) { try resources.get().scriptable } }
    package var appIntents: [AppIntent] { get throws(ApplicationsFailure) { try intents.get() } }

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

    package func infoPlistValue<Value: Decodable>(_: Value.Type, forKey key: String) throws(ApplicationsFailure) -> Value? {
        do {
            guard let root = try unsafe PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any], let raw = root[key] else { return nil }
            let encoded = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
            return try PropertyListDecoder().decode(Value.self, from: encoded)
        } catch {
            throw ApplicationsFailure(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let unread: [ApplicationsFailure] = [resources[case: \.failure], intents[case: \.failure]].compactMap(\.self)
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

    package init(at url: URL) throws(ApplicationsFailure) {
        try self.init(resolvedDirectory: Self.resolvedBundle(url))
    }

    private init(resolvedDirectory bundle: URL) throws(ApplicationsFailure) {
        let path = bundle.path(percentEncoded: false)
        let rawPlist: Data?
        let info: BundleInfo?
        do {
            rawPlist = try bundle.ifPresent { try Data(contentsOf: bundle.appending(components: "Contents", "Info.plist")) }
            info = try rawPlist.map { plist in try PropertyListDecoder().decode(BundleInfo.self, from: plist) }
        } catch {
            throw ApplicationsFailure(subject: path, reason: .foundation(error as NSError))
        }
        guard let rawPlist, let info, let identifier = info.identifier else { throw ApplicationsFailure(subject: "bundle identifier of \(path)", reason: .absent) }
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
        let resources: Result<Resources, ApplicationsFailure> = Result { () throws(ApplicationsFailure) in
            let values: URLResourceValues
            do {
                values = try bundle.resourceValues(forKeys: [.localizedNameKey, .applicationIsScriptableKey, .quarantinePropertiesKey])
            } catch {
                throw ApplicationsFailure(subject: path, reason: .foundation(error as NSError))
            }
            return Resources(name: values.localizedName, scriptable: values.applicationIsScriptable == true, quarantine: values.quarantineProperties.map(Quarantine.init))
        }
        let application = Bundle(url: bundle)
        let intents: Result<[AppIntent], ApplicationsFailure> = Result { () throws(ApplicationsFailure) in try AppIntent.declared(by: application) }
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

    package init(at url: URL, matching predicate: NSPredicate) throws(ApplicationsFailure) {
        try self.init(at: url)
        guard Self.matches(predicate, bundleIdentifier: identifier, displayName: name, bundle: self.url) else { throw ApplicationsFailure(subject: name, reason: .outsideScope) }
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

    private static func resolvedBundle(_ url: URL) throws(ApplicationsFailure) -> URL {
        let resolved: URL
        do {
            let isAlias = try url.ifPresent { try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true } == true
            resolved = isAlias ? try URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) : url
        } catch {
            throw ApplicationsFailure(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
        return resolvedDirectory(resolved)
    }

    static func resolvedDirectory(_ url: URL) -> URL {
        URL(filePath: url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false), directoryHint: .isDirectory)
    }

    // --- [DISCOVERY]

    @MainActor
    package static func search(_ predicate: NSPredicate, in directories: [URL]) -> some AsyncSequence<Listing, Never> & Sendable {
        let (listings, continuation) = AsyncStream<Listing>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (changes, changed) = AsyncStream<ApplicationsFailure?>.makeStream()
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
            for await batch in notices { changed.yield(batch[case: \.failure].map { failure in ApplicationsFailure(subject: failure.subject, reason: .file(failure)) }) }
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
            let updates = merge(NotificationCenter.default.messages(of: query, for: DidUpdateMessage.self, bufferSize: 1).map { _ in ApplicationsFailure?.none }, changes)
            var (held, watchFailures): ([URL: Held], [ApplicationsFailure]) = ([:], [])
            for await update in chain([ApplicationsFailure?.none].async, updates) {
                watchFailures += [update].compactMap(\.self)
                query.disableUpdates()
                let indexed = (0..<query.resultCount).map { index -> Result<URL, ApplicationsFailure> in
                    let item = query.result(at: index) as? NSMetadataItem
                    let path: String? = item?.value(forAttribute: NSMetadataItemPathKey) as? String
                    let name: String? = item?.value(forAttribute: NSMetadataItemDisplayNameKey) as? String
                    let subject: String = name.map { name in "Spotlight path of \(name)" } ?? "Spotlight item path"
                    return path.map { path in .success(URL(filePath: path, directoryHint: .isDirectory)) } ?? .failure(ApplicationsFailure(subject: subject, reason: .absent))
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

    package static func opening(_ document: URL, matching predicate: NSPredicate = NSPredicate(value: true)) async throws(ApplicationsFailure) -> Listing {
        let subject = document.isFileURL ? document.path(percentEncoded: false) : document.absoluteString
        if document.isFileURL {
            do { _ = try document.checkResourceIsReachable() } catch { throw ApplicationsFailure(subject: subject, reason: .foundation(error as NSError)) }
        }
        let candidates = [NSWorkspace.shared.urlForApplication(toOpen: document)].compactMap(\.self) + NSWorkspace.shared.urlsForApplications(toOpen: document)
        let (listing, _) = await read(candidates)
        let matched = listing.installations.filter { installation in matches(predicate, bundleIdentifier: installation.identifier, displayName: installation.name, bundle: installation.url) }
        guard !matched.isEmpty else {
            throw ApplicationsFailure(
                subject: subject,
                reason: .unmatched(SearchError(subject: "application opening \(subject)", query: nil, candidates: listing.installations.map(\.name))),
            )
        }
        return Listing(installations: matched, unreadable: listing.unreadable)
    }

    @concurrent
    private static func read(_ candidates: [URL], reusing held: [URL: Held] = [:]) async -> (listing: Listing, held: [URL: Held]) {
        let resolved = candidates.uniqued().map { candidate in
            Result { () throws(ApplicationsFailure) in try resolvedBundle(candidate) }
        }
        let bundles = Array(resolved.compactMap { $0[case: \.success] }.uniqued())
        let finished: Mutex<[URL: Held]> = Mutex([:])
        DispatchQueue.concurrentPerform(iterations: bundles.count) { index in
            let (url, plist): (URL, URL) = (bundles[index], bundles[index].appending(components: "Contents", "Info.plist"))
            let modified: Result<[Date?]?, any Error> = Result {
                try url.ifPresent {
                    let attributes: Date? = try url.resourceValues(forKeys: [.attributeModificationDateKey]).attributeModificationDate
                    let contents: Date? = try plist.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    return [attributes, contents]
                }
            }
            let entry: Held? =
                switch (modified, held[url]) {
                    case (.success(nil), _): nil
                    case (.success(let modified?), let kept?) where kept.modified == modified && !modified.contains(nil): kept
                    case (.success(let modified?), _): Held(modified: modified, read: Result { () throws(ApplicationsFailure) in try Self(resolvedDirectory: url) })
                    case (.failure(let error), _): Held(modified: [], read: .failure(ApplicationsFailure(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))))
                }
            finished.withLock { finished in finished[url] = entry }
        }
        let reads = finished.withLock { finished in finished }
        let ordered: [Result<Self, ApplicationsFailure>] = bundles.compactMap { url in reads[url]?.read }
        let unreadable: [ApplicationsFailure] = resolved.compactMap { $0[case: \.failure] } + ordered.compactMap { $0[case: \.failure] }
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
    fileprivate static func declared(by application: Bundle?) throws(ApplicationsFailure) -> [Self] {
        guard let application else { return [] }
        let url = application.bundleURL
        let folders = [application.builtInPlugInsURL, url.appending(components: "Contents", "Extensions", directoryHint: .isDirectory)].compactMap(\.self)
        let frameworks = [application.privateFrameworksURL, application.sharedFrameworksURL].compactMap(\.self)
        let extensions: [URL]
        do {
            let entries: [URL] = try folders.flatMap { folder throws -> [URL] in
                try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
            }
            extensions = try entries.filter { entry throws -> Bool in try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationExtension) == true }
        } catch {
            throw ApplicationsFailure(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
        var pending = OrderedSet([application] + extensions.compactMap(Bundle.init(url:)))
        var declared = OrderedSet<Self>()
        var next = pending.startIndex
        while next < pending.endIndex {
            let owner = pending[next]
            next += 1
            guard let metadata = owner.resourceURL?.appending(component: "Metadata.appintents", directoryHint: .isDirectory) else { continue }
            let (actions, package): (ActionsData?, PackageData?)
            do {
                (actions, package) = try (
                    metadata.ifPresent { try Data(contentsOf: metadata.appending(component: "extract.actionsdata")) }.map { data in try JSONDecoder().decode(ActionsData.self, from: data) },
                    metadata.ifPresent { try Data(contentsOf: metadata.appending(component: "extract.packagedata")) }.map { data in try JSONDecoder().decode(PackageData.self, from: data) },
                )
            } catch {
                throw ApplicationsFailure(subject: metadata.path(percentEncoded: false), reason: .foundation(error as NSError))
            }
            let intents: [Self] = (actions?.actions.values.sorted(using: KeyPathComparator(\.identifier)) ?? []).map { action in
                let title: String? = if let title = action.title { owner.localizedString(forKey: title.key, value: title.defaultValue, table: title.table) } else { nil }
                return Self(identifier: action.identifier, title: title, openAppWhenRun: action.openAppWhenRun, parameters: action.parameters)
            }
            declared.append(contentsOf: intents)
            let modules: [Substring] = (package?.includes ?? []).compactMap { include in
                let length: Substring = include.prefix(while: \.isNumber)
                return Int(length).map { count in include.dropFirst(length.count).prefix(count) }
            }
            pending.append(
                contentsOf: modules.compactMap { module in
                    frameworks.lazy.compactMap { folder in Bundle(url: folder.appending(component: module).appendingPathExtension(for: .framework)) }.first
                }
            )
        }
        return declared.elements
    }
}
