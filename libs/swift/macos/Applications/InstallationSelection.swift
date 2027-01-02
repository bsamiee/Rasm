internal import Algorithms
internal import AppKit
internal import CDarwin.Quarantine
internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
public import LightweightCodeRequirements
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    public enum Location: Hashable, Sendable {
        case systemApplications
        case applications
        case userApplications
        case networkApplications
        case folder
        case downloads
        case temporaryDirectory
        case readOnlyVolume
        case networkVolume
        case removableVolume
        case translocated(from: URL)
        case trash
        case missing

        init<Failure: Error>(
            of bundle: URL, original: URL?, local: Bool?, readOnly: Bool?, removable: Bool, temporary: Bool = false,
            contains: (FileManager.SearchPathDirectory, FileManager.SearchPathDomainMask) throws(Failure) -> Bool
        ) throws(Failure) {
            self =
                switch original {
                case let source? where source != bundle: .translocated(from: source)
                case _ where try contains(.trashDirectory, []): .trash
                case _ where local == false: try contains(.applicationDirectory, .networkDomainMask) ? .networkApplications : .networkVolume
                case _ where try contains(.applicationDirectory, .systemDomainMask): .systemApplications
                case _ where readOnly == true: .readOnlyVolume
                case _ where removable: .removableVolume
                case _ where temporary: .temporaryDirectory
                case _ where try contains(.downloadsDirectory, .userDomainMask): .downloads
                case _ where try contains(.applicationDirectory, .localDomainMask): .applications
                case _ where try contains(.applicationDirectory, .userDomainMask): .userApplications
                default: .folder
                }
        }

        fileprivate var attributes: (permanent: Bool, sharedInstallation: Bool?, source: URL?) {
            switch self {
            case .systemApplications, .applications: (true, true, nil)
            case .userApplications: (true, false, nil)
            case .folder: (true, nil, nil)
            case .translocated(let source): (false, nil, source)
            case .downloads, .temporaryDirectory, .readOnlyVolume, .networkApplications, .networkVolume, .removableVolume, .trash, .missing: (false, nil, nil)
            }
        }

        public var isPermanent: Bool { attributes.permanent }
    }
}

public struct InstallationSelection: Equatable, Sendable {
    public enum Preference: Sendable {
        case installed
        case current
        case ordered(@Sendable (Copy, Copy) -> Bool)
    }

    public enum Destination: Sendable {
        case applications(FileManager.SearchPathDomainMask)
        case directory(URL)
    }

    public struct Copy: Hashable, Sendable {
        public let installation: Installation
        public let location: Installation.Location
        public let teamIdentifier: String?

        fileprivate static func preferred(in copies: [Self]) -> Self? {
            let installed = copies.compactMap { copy in copy.location.attributes.sharedInstallation.map { (copy: copy, shared: $0) } }
            let versioned = installed.allSatisfy { $0.copy.installation.versionNumber != 0 }
            return installed.min { first, second in
                let (lhs, rhs) = (first.copy.installation, second.copy.installation)
                switch (first.shared, second.shared) {
                case (true, false): return true
                case (false, true): return false
                case _ where versioned && lhs.versionNumber != rhs.versionNumber: return lhs.versionNumber > rhs.versionNumber
                case (true, true), (false, false):
                    return switch (lhs.build ?? "").compare(rhs.build ?? "", options: .numeric) {
                    case .orderedAscending: false
                    case .orderedDescending: true
                    case .orderedSame: lhs.url.path(percentEncoded: false) < rhs.url.path(percentEncoded: false)
                    }
                }
            }?.copy
        }
    }

    public enum Outcome: Equatable, Sendable {
        case selected
        case moved(from: URL)
        case duplicate(of: Copy)
        case temporary(Installation.Location)
    }

    public enum Resolution: Equatable, Sendable {
        case current(InstallationSelection)
        case opened(RunningApplication)
        case temporary(InstallationSelection)
    }

    private let publisher: ProcessCodeRequirement
    public let origin: URL?
    public let current: Copy
    public let others: [Copy]
    public let unreadable: [Installation.Listing.Unreadable]
    public let selected: Copy

    init(
        publisher: ProcessCodeRequirement, movedFrom origin: URL? = nil, current: Copy, others: [Copy], unreadable: [Installation.Listing.Unreadable] = [],
        preferring preference: Preference = .installed
    ) {
        (self.publisher, self.origin, self.current, self.others, self.unreadable) = (publisher, origin, current, others, unreadable)
        let copies = [current] + others
        selected =
            switch preference {
            case .current: current
            case .ordered(let precedes): copies.min(by: precedes) ?? current
            case .installed: Copy.preferred(in: copies) ?? current
            }
    }

    static func owner(among instances: [ProcessInstance], including candidate: ProcessInstance? = nil) -> ProcessInstance? {
        chain(instances, [candidate].compacted()).min { first, second in (first.started, first.pid) < (second.started, second.pid) }
    }

    public var outcome: Outcome {
        switch origin {
        case _ where selected != current: .duplicate(of: selected)
        case _ where !current.location.isPermanent: .temporary(current.location)
        case let origin?: .moved(from: origin)
        case nil: .selected
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    public static func current() async throws(ApplicationError) -> Self {
        try await blocking { () throws(ApplicationError) in try ApplicationError.require(containing(ApplicationError.catching { try ProcessInstance.current().executable().url }), or: .absent) }
    }

    public static func containing(_ file: URL) throws(ApplicationError) -> Self? {
        let application = try ApplicationError.catching {
            let folders = try file.canonical().localPath.ancestors.map { folder in folder.url(isDirectory: true) }
            return try folders.last { folder in try folder.resourceValues(forKeys: [.isApplicationKey]).isApplication == true }
        }
        return try application.map { application throws(ApplicationError) in try Self(at: application) }
    }

    public var location: Location { get throws(ApplicationError) { try Self.location(of: url) } }

    public static func location(of bundle: URL) throws(ApplicationError) -> Location {
        try ApplicationError.catching {
            switch try bundle.status() {
            case nil: return .missing
            case .some:
                let directory = resolvedDirectory(bundle)
                let source = try obtain { unsafe (directory as CFURL).copyOriginalPath(error: $0) } as URL?
                let volume = try directory.currentResourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsLocalKey])
                let manager = FileManager.default
                var relationship = FileManager.URLRelationship.other
                try unsafe manager.getRelationship(&relationship, ofDirectoryAt: manager.temporaryDirectory, toItemAt: directory)
                return try Location(
                    of: directory, original: source.map(resolvedDirectory), local: volume.volumeIsLocal, readOnly: volume.volumeIsReadOnly,
                    removable: volume.volumeIsEjectable == true || volume.volumeIsRemovable == true, temporary: relationship == .contains
                ) { folder, domain in
                    try unsafe manager.getRelationship(&relationship, of: folder, in: domain, toItemAt: directory)
                    return relationship == .contains
                }
            }
        }
    }
}

extension InstallationSelection {

    // --- [READING]

    @concurrent public static func read(
        preferring preference: Preference = .installed, in directories: [URL]? = nil, matching expected: ProcessCodeRequirement? = nil
    ) async throws(ApplicationError) -> Self {
        let installation = try await Installation.current()
        let code = try ApplicationError.catching { try RunningCode.current() }
        let signature = try await ApplicationError.catching { try await code.validate() }
        let publisher = try ApplicationError.catching { try expected ?? signature.processRequirement }
        try ApplicationError.require(ApplicationError.catching { try code.satisfies(publisher) }, .refused)
        let requirement = try ApplicationError.catching { try OnDiskCodeRequirement(publisher) }
        let running = try await RunningApplication.all(bundleIdentifier: installation.identifier)
        let folders = directories ?? FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask, .systemDomainMask])
        let found = try await Installation.copies(ofBundleIdentifier: installation.identifier, including: running.compactMap(\.bundleURL), in: folders)
        let copies = await found.installations.filter { $0.url != installation.url }.concurrentMap { copy in
            await Result { () async throws(ApplicationError) -> Copy? in
                let other = try await ApplicationError.catching { try await CodeSignature(of: copy.url.localPath, matching: requirement, flags: .standardValidation) }
                return try await blocking { () throws(ApplicationError) in
                    try other.map { signature throws(ApplicationError) in
                        try copy.requireSelection()
                        return try Copy(installation: copy, location: copy.location, teamIdentifier: signature.teamIdentifier)
                    }
                }
            }.mapError { failure in Installation.Listing.Unreadable(url: copy.url, failure: failure) }
        }
        let (moved, current) = try await blocking { () throws(ApplicationError) in
            try (origin(), Copy(installation: installation, location: installation.location, teamIdentifier: signature.teamIdentifier))
        }
        return Self(
            publisher: publisher, movedFrom: moved, current: current, others: copies.compactMap { copy in copy.success.flatMap(\.self) }, unreadable: found.unreadable + copies.compactMap(\.failure),
            preferring: preference)
    }

    private static func origin() throws(ApplicationError) -> URL? {
        try ApplicationError.catching {
            let running = try ProcessInstance.current().executable().resolved()
            let isInPlace = try Bundle.main.executableURL.map { program in try FileError.ifPresent(program) { try program.canonical().localPath } == running }
            return isInPlace == false ? Bundle.main.bundleURL : nil
        }
    }

    // --- [RESOLUTION]

    @MainActor public static func resolve(
        preferring preference: Preference = .installed, in directories: [URL]? = nil, matching expected: ProcessCodeRequirement? = nil, opening documents: [URL] = [], force: Bool = false,
        within limit: Duration? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(ApplicationError) -> Resolution {
        @Sendable func start() async throws(ApplicationError) -> Resolution {
            let selection = try await read(preferring: preference, in: directories, matching: expected)
            try ApplicationError.checkCancellation()
            return switch (selection.outcome, preference) {
            case (.temporary, _): .temporary(selection)
            case (.selected, .current): .current(selection)
            case (.selected, .installed), (.selected, .ordered): try await selection.resolve(electingOwner: true, opening: documents, force: force)
            case (.duplicate, _), (.moved, _): try await selection.resolve(electingOwner: false, opening: documents, force: force)
            }
        }
        try ApplicationError.checkCancellation()
        return switch limit {
        case nil: try await start()
        case let limit?: try await Task.withDeadline(in: limit, clock: clock, or: .deadlineExpired, start)
        }
    }

    @MainActor private func resolve(electingOwner: Bool, opening documents: [URL], force: Bool) async throws(ApplicationError) -> Resolution {
        let own = try ApplicationError.catching { try ProcessInstance.current() }
        let session = try ApplicationError.catching { try audit_token_t.current() }
        func belongs(_ instance: RunningApplication) throws(ApplicationError) -> Bool {
            do {
                let process = instance.process
                func matches(_ token: audit_token_t) throws(any Error) -> Bool {
                    try token.auditSessionID == session.auditSessionID && token.effectiveUID == session.effectiveUID && RunningCode.execution(token).satisfies(publisher)
                }
                return try process.effectiveUID() == session.effectiveUID && matches(process.auditToken())
            } catch where instance.process.hasExited { return false } catch { throw ApplicationError(error) }
        }
        let selected = self.selected.installation
        let running = try await selected.runningInstances(countingStarting: true).filter { $0.process != own }
        let peers = try ApplicationError.catching { try running.filter(belongs) }
        try ApplicationError.require(running.allSatisfy { instance in instance.process.hasExited || peers.contains(instance) }, .refused)
        let first = Self.owner(among: peers.map(\.process), including: electingOwner ? own : nil)
        switch (first, documents.isEmpty) {
        case (own?, _):
            try await blocking { () throws(ApplicationError) in try selected.requireSelection() }
            let applications = try await RunningApplication.all(bundleIdentifier: selected.identifier)
            let rivals = applications.filter { instance in instance.process != own && self.others.contains { copy in copy.installation.runs(instance.application) } }
            let others = try ApplicationError.catching { try rivals.filter(belongs) }
            let failures = await (peers + others).concurrentMap { instance in await Result { () async throws(ApplicationError) in try await instance.quit(force: force) }.failure }
            try ApplicationError(failures)?.raise()
            try ApplicationError.checkCancellation()
            return .current(self)
        case (let peer?, true):
            let recipient = try ApplicationError.require(peers.first { $0.process == peer }, or: .notRunning)
            try ApplicationError.require(belongs(recipient), .refused)
            try NSRunningApplication.current.isActive ? recipient.activate() : recipient.requireLive()
            return .opened(recipient)
        case (nil, _), (.some, false):
            let opened = try await selected.open(documents: documents, existing: peers, stateRestoration: .system) { configuration in
                configuration.activates = NSRunningApplication.current.isActive
                configuration.createsNewApplicationInstance = origin != nil && current == self.selected && peers.isEmpty
            }
            try ApplicationError.require(opened.process != own, .alreadyRunning)
            try ApplicationError.require(belongs(opened), .refused)
            return .opened(opened)
        }
    }

    // --- [INSTALLING]

    @concurrent public func install(in destination: Destination = .applications(.localDomainMask), replacingExisting replaces: Bool = false) async throws(ApplicationError) -> Installation {
        try ApplicationError.require(current.location != .missing, .absent)
        let source = current.location.attributes.source ?? current.installation.url
        let folder =
            switch destination {
            case .applications(let domain): try ApplicationError.catching { try FileManager.default.url(for: .applicationDirectory, in: domain, appropriateFor: nil, create: true) }
            case .directory(let directory): directory
            }
        let target = Installation.resolvedDirectory(folder.appending(component: source.lastPathComponent, directoryHint: .isDirectory))
        let existing = replaces ? others.first { $0.installation.url == target }?.installation : nil
        let requirement = try ApplicationError.catching { try OnDiskCodeRequirement(publisher) }
        let installed = try await Installation.copy(from: source, into: folder, replacing: existing) { staged async throws(ApplicationError) in
            let matches = try await ApplicationError.catching { try await CodeSignature.satisfies(staged.localPath, requirement) }
            try ApplicationError.require(matches, .refused)
            let copied = try await Installation.read(at: staged)
            try ApplicationError.require(copied.identifier == current.installation.identifier, .refused)
            try await ApplicationError.require(existing?.runningInstances(countingStarting: true).isEmpty != false, .alreadyRunning)
        }
        try await installed.register(forceUpdate: existing != nil)
        return installed
    }
}

extension Installation {
    static func copy(from source: URL, into folder: URL, replacing existing: Self?, _ accept: (URL) async throws(ApplicationError) -> Void) async throws(ApplicationError) -> Self {
        let destination = folder.appending(component: source.lastPathComponent, directoryHint: .isDirectory)
        try await folder.withTemporaryDirectory { stage async throws(ApplicationError) in
            let staged = stage.appending(component: source.lastPathComponent, directoryHint: .isDirectory)
            try await ApplicationError.catching { try await source.localPath.copy(to: staged.localPath, options: [.all, .recursive, .noFollow, .exclusive]) }
            try await accept(staged)
            try await blocking { () throws(ApplicationError) in
                try existing?.requireSelection()
                try ApplicationError.catching {
                    let target = try folder.canonical().appending(component: destination.lastPathComponent, directoryHint: .isDirectory)
                    try ApplicationError.require(existing == nil || existing?.url == target, .refused)
                    try staged.localPath.rename(to: target.localPath, options: existing == nil ? .exclusive : .swap)
                }
            }
        }
        return try await read(at: destination)
    }
}
