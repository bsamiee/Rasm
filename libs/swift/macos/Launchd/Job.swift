package import CasePaths
import Configuration
package import Encoding
import Files
package import Foundation
import Logging
package import Processes
import ServiceManagement
import Subprocess
import Synchronization
package import System
import Telemetry
import UniformTypeIdentifiers
package import XPC
import launch

// --- [MODELS] --------------------------------------------------------------------------

package struct Job: Sendable {
    enum Kind: CaseIterable, Sendable {
        case agent
        case daemon

        var placement: (folder: String, service: (String) -> SMAppService, domain: String?) {
            switch self {
                case .agent: ("LaunchAgents", SMAppService.agent(plistName:), "gui/\(getuid())")
                case .daemon: ("LaunchDaemons", SMAppService.daemon(plistName:), nil)
            }
        }
    }

    @CasePathable
    package enum ExitTimeOut: Decodable, Sendable {
        case systemDefined
        case infinite
        case bounded(Duration)

        package init(from decoder: any Decoder) throws {
            let seconds: Int = try decoder.singleValueContainer().decode(Int.self)
            self =
                switch seconds {
                    case 1...: .bounded(.seconds(seconds))
                    case 0: .infinite
                    default: .systemDefined
                }
        }
    }

    private struct Declaration: Decodable {
        struct Enabled: Decodable {
            let isEnabled: Bool

            init(from decoder: any Decoder) throws {
                isEnabled = try decoder.singleValueContainer().decodeIfMatching(Bool.self) ?? true
            }
        }

        struct Names: Decodable {
            let names: Set<String>

            init(from decoder: any Decoder) throws {
                names = Set(try decoder.singleValueContainer().decode([String: Enabled].self).filter(\.value.isEnabled).keys)
            }
        }

        private enum CodingKeys: CaseIterable, CodingKey {
            case label
            case bundleProgram
            case program
            case programArguments
            case workingDirectory
            case keepAlive
            case exitTimeOut
            case sockets
            case machServices
            case launchEvents

            private static let named: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { (key: Self) -> (String, Self) in (key.stringValue, key) })

            init?(stringValue: String) {
                guard let key = Self.named[stringValue] else { return nil }
                self = key
            }

            var stringValue: String {
                switch self {
                    case .label: LAUNCH_JOBKEY_LABEL
                    case .bundleProgram: LAUNCH_JOBKEY_BUNDLEPROGRAM
                    case .program: LAUNCH_JOBKEY_PROGRAM
                    case .programArguments: LAUNCH_JOBKEY_PROGRAMARGUMENTS
                    case .workingDirectory: LAUNCH_JOBKEY_WORKINGDIRECTORY
                    case .keepAlive: LAUNCH_JOBKEY_KEEPALIVE
                    case .exitTimeOut: LAUNCH_JOBKEY_EXITTIMEOUT
                    case .sockets: LAUNCH_JOBKEY_SOCKETS
                    case .machServices: LAUNCH_JOBKEY_MACHSERVICES
                    case .launchEvents: LAUNCH_JOBKEY_LAUNCHEVENTS
                }
            }
        }

        let label: String
        let bundleProgram: String?
        let program: String?
        let programArguments: [String]?
        let workingDirectory: String?
        let keepAlive: Enabled?
        let exitTimeOut: ExitTimeOut?
        let sockets: Names?
        let machServices: Names?
        let launchEvents: Names?
    }

    let label: String
    let kind: Kind
    let program: Executable
    let plist: URL
    let contents: Data
    let keepAlive: Bool
    package let exitTimeOut: ExitTimeOut
    let sockets: Set<String>
    package let machServices: Set<String>
    let launchEvents: Set<String>
}

// --- [ERRORS] --------------------------------------------------------------------------

package struct LaunchdFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case noExecutable
        case undeclared
        case ambiguous([String])
        case alreadyHandled
        case requiresApproval
        case process(ProcessFailure)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .process(let error as any Error), .system(let error as any Error), .foundation(let error as any Error): [NSUnderlyingErrorKey: error]
            case .noExecutable, .undeclared, .ambiguous, .alreadyHandled, .requiresApproval: [:]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Job {
    // --- [DECLARATION]

    init(_ plist: URL, in bundle: URL, kind: Kind) throws(LaunchdFailure) {
        let path = plist.path(percentEncoded: false)
        let contents: Data
        let declared: Declaration
        do {
            contents = try Data(contentsOf: plist)
            declared = try PropertyListDecoder().decode(Declaration.self, from: contents)
        } catch {
            throw LaunchdFailure(subject: path, reason: .foundation(error as NSError))
        }
        let program: Executable =
            switch (declared.bundleProgram, declared.program, declared.programArguments?.first) {
                case (let relative?, _, _): .path(FilePath(bundle.path(percentEncoded: false)).appending(relative))
                case (nil, let absolute?, _) where FilePath(absolute).isAbsolute: .path(FilePath(absolute))
                case (nil, nil, let name?) where FilePath.Component(name) != nil: .name(name)
                case (nil, nil, let argument?): .path(FilePath(declared.workingDirectory ?? "/").pushing(FilePath(argument)))
                case (nil, _, _): throw LaunchdFailure(subject: path, reason: .noExecutable)
            }
        self.init(
            label: declared.label,
            kind: kind,
            program: program,
            plist: plist,
            contents: contents,
            keepAlive: declared.keepAlive?.isEnabled ?? false,
            exitTimeOut: declared.exitTimeOut ?? .systemDefined,
            sockets: declared.sockets?.names ?? [],
            machServices: declared.machServices?.names ?? [],
            launchEvents: declared.launchEvents?.names ?? [],
        )
    }

    package static func declared(in bundle: URL) throws(LaunchdFailure) -> [Self] {
        try Kind.allCases.map { (kind: Kind) throws(LaunchdFailure) -> [Self] in
            let folder = bundle.appending(components: "Contents", "Library", kind.placement.folder, directoryHint: .isDirectory)
            let files: [URL]
            do { files = try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? [] } catch {
                throw LaunchdFailure(subject: folder.path(percentEncoded: false), reason: .foundation(error as NSError))
            }
            return try files.filter { (file: URL) -> Bool in UTType(filenameExtension: file.pathExtension) == .propertyList }
                .sorted(using: KeyPathComparator(\.lastPathComponent))
                .map { (file: URL) throws(LaunchdFailure) -> Self in try Self(file, in: bundle, kind: kind) }
        }
        .flatMap(\.self)
    }

    @concurrent
    package static func current() async throws(LaunchdFailure) -> Self {
        let process: pid_t = getpid()
        let executable: FilePath
        do throws(Errno) { executable = try ProcessInstance(of: process).executable() } catch { throw LaunchdFailure(subject: String(process), reason: .system(error)) }
        for folder in sequence(state: executable, next: { (folder: inout FilePath) -> FilePath? in folder.removeLastComponent() ? folder : nil }) {
            var declaring: [Self] = []
            for job in try declared(in: URL(filePath: folder.string, directoryHint: .isDirectory)) where try await job.installed == executable {
                declaring.append(job)
            }
            switch (declaring.first, declaring.count) {
                case (_, 0): continue
                case (let job?, 1): return job
                case (_, _): throw LaunchdFailure(subject: executable.string, reason: .ambiguous(declaring.map(\.label)))
            }
        }
        throw LaunchdFailure(subject: executable.string, reason: .undeclared)
    }

    private var installed: FilePath? {
        get async throws(LaunchdFailure) {
            let resolved: FilePath
            do throws(SubprocessError) {
                resolved = try await program.resolveExecutablePath(in: .custom(["PATH": _PATH_STDPATH]))
            } catch  where error.code == .executableNotFound {
                return nil
            } catch {
                throw LaunchdFailure(subject: label, reason: .process(ProcessFailure(subject: "\(program)", error)))
            }
            let url = URL(filePath: resolved.string)
            do throws(Errno) {
                return try url.ifPresent { () throws(Errno) -> FilePath in FilePath(try url.canonical().path(percentEncoded: false)) }
            } catch {
                throw LaunchdFailure(subject: resolved.string, reason: .system(error))
            }
        }
    }

    // --- [REGISTRATION]

    private static let logger = Logger(label: String(reflecting: Self.self))

    @concurrent
    package func register() async throws(LaunchdFailure) {
        let identity = ProgramIdentity.current
        let keys = (plist: ConfigKey("agents.registered.\(label).plist"), program: ConfigKey("agents.registered.\(label).program"))
        let executable: FilePath? = try await installed
        let cdHash: Data?
        do throws(ProcessFailure) { cdHash = try executable.flatMap { (path: FilePath) throws(ProcessFailure) -> Data? in try ProcessInstance.signingInformation(of: path)?.unique } } catch {
            throw LaunchdFailure(subject: label, reason: .process(error))
        }
        let rewritten: Bool = identity.settings.bytes(forKey: keys.plist).map(Data.init) != contents
        let replaced: Bool = identity.settings.bytes(forKey: keys.program).map(Data.init) != cdHash
        let placement = kind.placement
        let service: SMAppService = placement.service(plist.lastPathComponent)
        let relaunched: Bool = keepAlive || !sockets.isEmpty || !machServices.isEmpty || !launchEvents.isEmpty
        let restarting: String? = relaunched ? placement.domain.map { (domain: String) -> String in "\(domain)/\(label)" } : nil
        let metadata: Logger.Metadata = ["label": "\(label, privacy: .public)"]
        let changed = await Result { () async throws in
            switch (service.status, rewritten, replaced, restarting) {
                case (.notRegistered, _, _, _), (.notFound, _, _, _):
                    try service.register()
                case (.enabled, true, _, _), (.enabled, false, true, nil):
                    Self.logger.info("job.reregister", metadata: metadata)
                    try await service.unregister()
                    try service.register()
                case (.enabled, false, true, let target?):
                    Self.logger.info("job.restart", metadata: metadata)
                    try await Subprocess.Configuration(executable: .name("launchctl"), arguments: ["kickstart", "-k", target])
                        .run(input: .none, output: .discarded, error: .string(limit: 1 << 20)) { _ in }
                case (.enabled, false, false, _), (.requiresApproval, _, _, _):
                    break
                @unknown default:
                    break
            }
        }
        switch (service.status, changed) {
            case (.requiresApproval, _): throw LaunchdFailure(subject: label, reason: .requiresApproval)
            case (_, .failure(let error as ProcessFailure)): throw LaunchdFailure(subject: label, reason: .process(error))
            case (_, .failure(let error)): throw LaunchdFailure(subject: label, reason: .foundation(error as NSError))
            case (_, .success):
                identity.store(contents, forKey: keys.plist)
                identity.store(cdHash, forKey: keys.program)
        }
    }

    // --- [CHECK_IN]

    private static let handled = Mutex<Set<String>>([])

    package static func checkIn(
        events handler: @escaping @Sendable (_ stream: String, _ event: XPCDictionary) -> Void
    ) async throws(LaunchdFailure) -> [String: Result<[FileDescriptor], LaunchdFailure>] {
        let job: Self = try await current()
        try handled.withLock { (streams: inout Set<String>) throws(LaunchdFailure) in
            guard streams.isDisjoint(with: job.launchEvents) else { throw LaunchdFailure(subject: job.label, reason: .alreadyHandled) }
            for stream in job.launchEvents { unsafe xpc_set_event_stream_handler(stream, nil) { (event: xpc_object_t) in handler(stream, XPCDictionary(event)) } }
            streams.formUnion(job.launchEvents)
        }
        return job.sockets.reduce(into: [:]) { (activated: inout [String: Result<[FileDescriptor], LaunchdFailure>], name: String) in
            withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Int32>.self, capacity: 1) { (slot: UnsafeMutableBufferPointer<UnsafeMutablePointer<Int32>>) in
                var count = 0
                let status: Int32 = unsafe launch_activate_socket(name, slot.baseAddress, &count)
                switch status {
                    case 0:
                        defer { unsafe free(slot[0]) }
                        activated[name] = .success(unsafe UnsafeBufferPointer(start: slot[0], count: count).map(FileDescriptor.init(rawValue:)))
                    case ESRCH:
                        break
                    default:
                        activated[name] = .failure(LaunchdFailure(subject: name, reason: .system(Errno(rawValue: status))))
                }
            }
        }
    }
}
