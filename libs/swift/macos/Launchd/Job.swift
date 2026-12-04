package import CasePaths
import Configuration
package import Encoding
import Files
package import Foundation
import LightweightCodeRequirements
import Logging
package import Processes
import ServiceManagement
import Synchronization
package import System
package import Telemetry
import UniformTypeIdentifiers
package import XPC
import launch

// --- [MODELS] --------------------------------------------------------------------------

package struct Job: Sendable {
    enum Kind: CaseIterable, Sendable {
        case agent
        case daemon
    }

    private struct Declaration: Decodable {
        struct Ignored: Decodable {
            init(from _: any Decoder) {}
        }

        struct Names: Decodable {
            let names: Set<String>

            init(from decoder: any Decoder) throws {
                names = Set(try decoder.singleValueContainer().decode([String: Ignored].self).keys)
            }
        }

        struct KeepAlive: Decodable {
            let always: Bool

            init(from decoder: any Decoder) throws {
                always = try decoder.singleValueContainer().decodeIfMatching(Bool.self) ?? false
            }
        }

        private enum CodingKeys: CaseIterable, CodingKey {
            case label
            case bundleProgram
            case program
            case programArguments
            case keepAlive
            case exitTimeOut
            case sockets
            case machServices
            case launchEvents

            init?(stringValue: String) {
                guard let key = Self.allCases.first(where: { (key: Self) -> Bool in key.stringValue == stringValue }) else { return nil }
                self = key
            }

            var stringValue: String {
                switch self {
                    case .label: LAUNCH_JOBKEY_LABEL
                    case .bundleProgram: LAUNCH_JOBKEY_BUNDLEPROGRAM
                    case .program: LAUNCH_JOBKEY_PROGRAM
                    case .programArguments: LAUNCH_JOBKEY_PROGRAMARGUMENTS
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
        let keepAlive: KeepAlive?
        let exitTimeOut: Int?
        let sockets: Names?
        let machServices: Names?
        let launchEvents: Names?
    }

    let label: String
    let kind: Kind
    let program: URL
    let plist: URL
    let contents: Data
    let keepAlive: Bool
    package let exitTimeOut: Duration?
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
            case .noExecutable, .undeclared, .ambiguous, .requiresApproval: [:]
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
        let stated = declared.bundleProgram.map { program in bundle.appending(path: program) } ?? (declared.program ?? declared.programArguments?.first).map { program in URL(filePath: program) }
        guard let program = stated else { throw LaunchdFailure(subject: path, reason: .noExecutable) }
        self.init(
            label: declared.label,
            kind: kind,
            program: program,
            plist: plist,
            contents: contents,
            keepAlive: declared.keepAlive?.always ?? false,
            exitTimeOut: declared.exitTimeOut.flatMap { seconds in seconds > 0 ? .seconds(seconds) : nil },
            sockets: declared.sockets?.names ?? [],
            machServices: declared.machServices?.names ?? [],
            launchEvents: declared.launchEvents?.names ?? [],
        )
    }

    package static func declared(in bundle: URL) throws(LaunchdFailure) -> [Self] {
        try Kind.allCases.map { (kind: Kind) throws(LaunchdFailure) -> [Self] in
            let name: String =
                switch kind {
                    case .agent: "LaunchAgents"
                    case .daemon: "LaunchDaemons"
                }
            let folder = bundle.appending(components: "Contents", "Library", name, directoryHint: .isDirectory)
            let files: [URL]
            do { files = try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? [] } catch {
                throw LaunchdFailure(subject: folder.path(percentEncoded: false), reason: .foundation(error as NSError))
            }
            return try files.filter { (file: URL) -> Bool in UTType(filenameExtension: file.pathExtension)?.conforms(to: .propertyList) == true }
                .sorted(using: KeyPathComparator(\.lastPathComponent))
                .map { (file: URL) throws(LaunchdFailure) -> Self in try Self(file, in: bundle, kind: kind) }
        }
        .flatMap(\.self)
    }

    package static func current() throws(LaunchdFailure) -> Self {
        let process: pid_t = getpid()
        let executable: FilePath
        do throws(Errno) { executable = try ProcessInstance(of: process).executable() } catch { throw LaunchdFailure(subject: String(process), reason: .system(error)) }
        for folder in sequence(state: executable, next: { (folder: inout FilePath) -> FilePath? in folder.removeLastComponent() ? folder : nil }) {
            let declaring: [Self] = try declared(in: URL(filePath: folder.string, directoryHint: .isDirectory)).filter { (job: Self) throws(LaunchdFailure) -> Bool in
                try job.installed == executable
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
        get throws(LaunchdFailure) {
            do throws(Errno) {
                return try program.ifPresent { () throws(Errno) -> FilePath in FilePath(try program.canonical().path(percentEncoded: false)) }
            } catch {
                throw LaunchdFailure(subject: program.path(percentEncoded: false), reason: .system(error))
            }
        }
    }

    // --- [REGISTRATION]

    private static let logger = Logger(label: String(reflecting: Self.self))

    private func ifAlive<Value>(_ body: () throws(Errno) -> Value) throws(LaunchdFailure) -> Value? {
        do throws(Errno) { return try body() } catch  where error == .noSuchProcess { return nil } catch { throw LaunchdFailure(subject: label, reason: .system(error)) }
    }

    @concurrent
    package func register(for identity: ProgramIdentity) async throws(LaunchdFailure) {
        let cdHash: Data?
        do throws(ProcessFailure) { cdHash = try ProcessInstance.current().signingInformation()?.unique } catch { throw LaunchdFailure(subject: identity.identifier, reason: .process(error)) }
        let location: String = plist.path(percentEncoded: false)
        let keys = (
            plist: ConfigKey("agents.registered.\(label).plist"), program: ConfigKey("agents.registered.\(label).program"),
            location: ConfigKey("agents.registered.\(label).location"),
        )
        let rewritten: Bool = identity.settings.bytes(forKey: keys.plist).map(Data.init) != contents
        let relocated: Bool = identity.settings.string(forKey: keys.location) != location
        let replaced: Bool = identity.settings.bytes(forKey: keys.program).map(Data.init) != cdHash
        let relaunched: Bool = kind == .agent && (keepAlive || !sockets.isEmpty || !machServices.isEmpty || !launchEvents.isEmpty)
        let service: SMAppService =
            switch kind {
                case .agent: .agent(plistName: plist.lastPathComponent)
                case .daemon: .daemon(plistName: plist.lastPathComponent)
            }
        let status: SMAppService.Status = service.status
        let inspected: Bool = status == .enabled && relaunched && !rewritten && !relocated
        let executable: FilePath? = try inspected ? installed : nil
        let installedSigning: SigningInformation?
        do throws(ProcessFailure) { installedSigning = try executable.flatMap { (path: FilePath) throws(ProcessFailure) -> SigningInformation? in try ProcessInstance.signingInformation(of: path) } } catch {
            throw LaunchdFailure(subject: label, reason: .process(error))
        }
        let running: [ProcessInstance]
        do throws(ProcessFailure) {
            running = try installedSigning.map { (signing: SigningInformation) throws(ProcessFailure) -> [ProcessInstance] in
                let requirement: ProcessCodeRequirement
                do {
                    requirement = try ProcessCodeRequirement.allOf {
                        SigningIdentifier(signing.identifier)
                        if let team = signing.teamIdentifier { TeamIdentifier(team) }
                    }
                } catch {
                    throw ProcessFailure(subject: signing.identifier, error)
                }
                return try ProcessInstance.all(satisfying: requirement)
            } ?? []
        } catch {
            throw LaunchdFailure(subject: label, reason: .process(error))
        }
        let current: [ProcessInstance] = try running.filter { (instance: ProcessInstance) throws(LaunchdFailure) -> Bool in
            guard try ifAlive({ () throws(Errno) -> FilePath in try instance.executable() }) == executable else { return false }
            do throws(ProcessFailure) { return try instance.runsInstalledCode() } catch  where error.reason == .system(.noSuchProcess) { return false } catch {
                throw LaunchdFailure(subject: label, reason: .process(error))
            }
        }
        let stale: Bool = !running.isEmpty && (replaced || current.isEmpty)
        let stopped: Bool = inspected && keepAlive && running.isEmpty
        let reregistering: Bool = rewritten || relocated || stopped || (replaced && !relaunched)
        let terminated: [ProcessInstance] = stale ? running : []
        let metadata: Logger.Metadata = [
            "label": "\(label, privacy: .public)", "rewritten": .stringConvertible(rewritten), "relocated": .stringConvertible(relocated),
            "replaced": .stringConvertible(replaced), "stale": .stringConvertible(stale), "stopped": .stringConvertible(stopped),
        ]
        if stale { Self.logger.info("job.terminate", metadata: metadata) }
        for instance in terminated { _ = try ifAlive { () throws(Errno) in try instance.signal(SIGTERM) } }
        for instance in terminated { _ = await instance.exits().first { _ in true } }
        let registered = await Result { () async throws in
            switch status {
                case .enabled where reregistering:
                    Self.logger.info("job.reregister", metadata: metadata)
                    try await service.unregister()
                    try service.register()
                case .notRegistered, .notFound:
                    try service.register()
                case .enabled, .requiresApproval:
                    break
                @unknown default:
                    break
            }
        }
        switch (service.status, registered) {
            case (.requiresApproval, _): throw LaunchdFailure(subject: label, reason: .requiresApproval)
            case (_, .failure(let error)): throw LaunchdFailure(subject: label, reason: .foundation(error as NSError))
            case (_, .success):
                identity.store(contents, forKey: keys.plist)
                identity.store(cdHash, forKey: keys.program)
                identity.store(location, forKey: keys.location)
        }
    }

    // --- [CHECK_IN]

    private static let checkedIn = Atomic<Bool>(false)

    package func checkIn(events handler: @escaping @Sendable (_ stream: String, _ event: XPCDictionary) -> Void) throws(LaunchdFailure) -> [String: [FileDescriptor]] {
        guard !Self.checkedIn.exchange(true, ordering: .relaxed) else { throw LaunchdFailure(subject: label, reason: .system(.alreadyInProcess)) }
        let activated: [(String, [FileDescriptor])] = try sockets.map { (name: String) throws(LaunchdFailure) -> (String, [FileDescriptor]) in
            try withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Int32>.self, capacity: 1) {
                (slot: UnsafeMutableBufferPointer<UnsafeMutablePointer<Int32>>) throws(LaunchdFailure) -> (String, [FileDescriptor]) in
                var count = 0
                let status: Int32 = unsafe launch_activate_socket(name, slot.baseAddress, &count)
                guard status == 0 else { throw LaunchdFailure(subject: name, reason: .system(Errno(rawValue: status))) }
                defer { unsafe free(slot[0]) }
                return unsafe (name, UnsafeBufferPointer(start: slot[0], count: count).map(FileDescriptor.init(rawValue:)))
            }
        }
        for stream in launchEvents { unsafe xpc_set_event_stream_handler(stream, nil) { (event: xpc_object_t) in handler(stream, XPCDictionary(event)) } }
        return Dictionary(uniqueKeysWithValues: activated)
    }
}
