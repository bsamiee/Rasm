internal import Applications
internal import CasePaths
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
public import ServiceManagement
public import System
internal import UniformTypeIdentifiers
internal import launch

// --- [TYPES] ---------------------------------------------------------------------------

struct LaunchdPlist: Decodable, Sendable {
    @CasePathable enum ExitTimeout: Equatable, Sendable {
        case inherited
        case unbounded
        case after(Duration)
    }

    let label: String
    let machServices: Set<String>
    let exitTimeout: ExitTimeout
    private enum Executable {
        case bundleRelative(FilePath)
        case program(FilePath)
        case command(FilePath)
    }
    private let executable: Executable?

    init(from decoder: any Decoder) throws(any Error) {
        let job = try decoder.container(keyedBy: StringCodingKey.self)
        func read<Value: Decodable>(_ key: String) throws(any Error) -> Value? { try job.decodeIfPresent(Value.self, forKey: StringCodingKey(stringValue: key)) }
        label = try job.decode(String.self, forKey: StringCodingKey(stringValue: LAUNCH_JOBKEY_LABEL))
        let relative: String? = try read(LAUNCH_JOBKEY_BUNDLEPROGRAM)
        let absolute: String? = try read(LAUNCH_JOBKEY_PROGRAM)
        let arguments: [String]? = try read(LAUNCH_JOBKEY_PROGRAMARGUMENTS)
        func path(_ text: String) -> FilePath? { text.isEmpty || text.utf8.contains(0) ? nil : FilePath(text) }
        executable =
            switch (relative, absolute, arguments?.first) {
            case (let value?, _, _): path(value).map(Executable.bundleRelative)
            case (nil, let value?, _): path(value).map(Executable.program)
            case (nil, nil, let command): command.flatMap(path).map(Executable.command)
            }
        let seconds: Int64? = try read(LAUNCH_JOBKEY_EXITTIMEOUT)
        exitTimeout =
            switch seconds {
            case nil: .inherited
            case 0?: .unbounded
            case let value? where value > 0: .after(.seconds(value))
            case .some: throw DecodingError.dataCorruptedError(forKey: StringCodingKey(stringValue: LAUNCH_JOBKEY_EXITTIMEOUT), in: job, debugDescription: LAUNCH_JOBKEY_EXITTIMEOUT)
            }
        let key = StringCodingKey(stringValue: LAUNCH_JOBKEY_MACHSERVICES)
        let entries = try job.contains(key) ? job.nestedContainer(keyedBy: StringCodingKey.self, forKey: key) : nil
        machServices =
            try entries.map { services in
                Set(
                    try services.allKeys.compactMap { name in
                        do { return try services.decode(Bool.self, forKey: name) ? name.stringValue : nil } catch DecodingError.typeMismatch {
                            _ = try services.nestedContainer(keyedBy: StringCodingKey.self, forKey: name)
                            return name.stringValue
                        }
                    })
            } ?? []
    }

    static func isPropertyList(_ file: URL) throws(any Error) -> Bool { try file.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .propertyList) == true }

    static func files(in directory: URL) throws(HostingError) -> [URL] {
        let files = try HostingError.catching(at: directory) {
            try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
        }
        return files.sorted(using: KeyPathComparator(\URL.lastPathComponent, comparator: String.StandardComparator.lexical))
    }

    static func read(_ data: Data, from file: URL, in bundle: URL) throws(HostingError) -> (job: Self, executable: FilePath) {
        let job = try HostingError.catching(at: file) { try PropertyListDecoder().decode(Self.self, from: data) }
        return try (job, HostingError.require(job.resolveExecutable(in: bundle), or: .noExecutable(file)))
    }

    func resolveExecutable(in bundle: URL, isExecutable: (FilePath) -> Bool = { candidate in unsafe candidate.withPlatformString { path in unsafe access(path, X_OK) == 0 } }) -> FilePath? {
        switch executable {
        case .bundleRelative(let path)? where path.isRelative:
            let root = FilePath(bundle.path(percentEncoded: false)).lexicallyNormalized()
            return root.lexicallyResolving(path).flatMap { $0 == root ? nil : $0 }
        case .program(let path)? where path.isAbsolute, .command(let path)? where path.isAbsolute: return path
        case .command(let path)? where path.components.count == 1 && path.lastComponent?.kind == .regular:
            return _PATH_STDPATH.split(separator: ":").lazy.map { FilePath(String($0)).appending(path.components) }.first(where: isExecutable)
        case .command?, .bundleRelative?, .program?, nil: return nil
        }
    }
}

public struct LaunchdJob: Hashable, Sendable {
    public let label: String
    public let file: URL
    public let executable: FilePath

    public init(contentsOf file: URL, in bundle: URL? = nil) throws(HostingError) {
        let data = try HostingError.catching(at: file) { try Data(contentsOf: file) }
        let (job, executable) = try LaunchdPlist.read(data, from: file, in: bundle ?? file.deletingLastPathComponent())
        (label, self.file, self.executable) = (job.label, file, executable)
    }

    public static var windowServer: Self {
        get throws(HostingError) {
            let library = try HostingError.catching { try FileManager.default.url(for: .libraryDirectory, in: .systemDomainMask, appropriateFor: nil, create: false) }
            return try Self(contentsOf: library.appending(components: LaunchdService.daemonDirectory, "com.apple.WindowServer").appendingPathExtension(for: .propertyList))
        }
    }

    public var status: SMAppService.Status { SMAppService.statusForLegacyPlist(at: file) }

    private static var folders: [URL] {
        LaunchdService.folders.flatMap { folder in
            FileManager.default.urls(for: .libraryDirectory, in: folder.domains).map { library in library.appending(component: folder.name, directoryHint: .isDirectory) }
        }
    }

    @concurrent public static func enabled(launching bundleIdentifiers: Set<String>) async throws(HostingError) -> (jobs: [String: Set<Self>], failures: [HostingError]) {
        let bundles = try HostingError.catching { try ApplicationProcesses.bundles(of: bundleIdentifiers) }
        let copies = bundles.values.flatMap(\.self)
        let listing = installed { program in ApplicationProcesses.contains(program, in: copies) }
        let enabled = listing.installed.filter { job in job.status == .enabled }
        return (bundles.mapValues { copies in Set(enabled.filter { job in ApplicationProcesses.contains(job.executable, in: copies) }) }, listing.failures)
    }

    static func installed(in folders: [URL] = Self.folders, launching matches: (FilePath) -> Bool = { _ in true }) -> (installed: [Self], failures: [HostingError]) {
        let directories = folders.map { folder in Result { () throws(HostingError) in try LaunchdPlist.files(in: folder) } }
        let files = directories.compactMap(\.success).joined().map { file in
            (file: file, propertyList: Result { () throws(HostingError) in try HostingError.catching(at: file) { try LaunchdPlist.isPropertyList(file) } })
        }
        let results = files.filter { $0.propertyList.success != false }.map { entry in entry.propertyList.flatMap { _ in Result { () throws(HostingError) in try Self(contentsOf: entry.file) } } }
        let jobs = results.compactMap(\.success).filter { matches($0.executable) }
        return (jobs, directories.compactMap(\.failure) + results.compactMap(\.failure))
    }
}
