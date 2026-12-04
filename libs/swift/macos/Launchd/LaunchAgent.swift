import CDarwin
package import CasePaths
import Configuration
package import Encoding
import Files
package import Foundation
import Logging
package import Processes
import ServiceManagement
package import System
package import Telemetry
import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

package struct LaunchAgent: Sendable {
    enum KeepAlive: Decodable, Sendable {
        private struct Ignored: Decodable {
            init(from _: any Decoder) {}
        }

        case demand
        case always
        case conditions

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let kept = try value.decodeIfMatching(Bool.self) {
                self = kept ? .always : .demand
                return
            }
            self = try value.decode([String: Ignored].self).isEmpty ? .demand : .conditions
        }
    }

    private struct Declaration: Decodable {
        private enum CodingKeys: String, CodingKey {
            case label = "Label"
            case bundleProgram = "BundleProgram"
            case program = "Program"
            case arguments = "ProgramArguments"
            case keepAlive = "KeepAlive"
            case exitTimeOut = "ExitTimeOut"
            case throttleInterval = "ThrottleInterval"
        }

        let label: String
        let bundleProgram: String?
        let program: String?
        let arguments: [String]?
        let keepAlive: KeepAlive?
        let exitTimeOut: Int?
        let throttleInterval: Int?
    }

    let label: String
    let program: URL
    let plist: URL
    let contents: Data
    let keepAlive: KeepAlive
    package let exitTimeOut: Duration?
    let throttleInterval: Duration
}

// --- [ERRORS] --------------------------------------------------------------------------

package struct LaunchdFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case noExecutable
        case awaitsLoginItemApproval
        case process(ProcessFailure)
        case system(Errno)
        case foundation(NSError)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .process(let failure): [NSUnderlyingErrorKey: failure]
            case .system(let error): [NSUnderlyingErrorKey: error]
            case .foundation(let error): [NSUnderlyingErrorKey: error]
            case .noExecutable, .awaitsLoginItemApproval, .cancelled: [:]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchAgent {
    private static let logger = Logger(label: String(reflecting: Self.self))

    init(_ plist: URL, in bundle: URL) throws(LaunchdFailure) {
        let path = plist.path(percentEncoded: false)
        let contents: Data
        let declared: Declaration
        do {
            contents = try Data(contentsOf: plist)
            declared = try PropertyListDecoder().decode(Declaration.self, from: contents)
        } catch {
            throw LaunchdFailure(subject: path, reason: .foundation(error as NSError))
        }
        let stated = declared.bundleProgram.map { program in bundle.appending(path: program) } ?? (declared.program ?? declared.arguments?.first).map { program in URL(filePath: program) }
        guard let program = stated else { throw LaunchdFailure(subject: path, reason: .noExecutable) }
        self.init(
            label: declared.label,
            program: program,
            plist: plist,
            contents: contents,
            keepAlive: declared.keepAlive ?? .demand,
            exitTimeOut: declared.exitTimeOut.flatMap { seconds in seconds > 0 ? .seconds(seconds) : nil },
            throttleInterval: .seconds(declared.throttleInterval ?? 10),
        )
    }

    package static func declared(in bundle: URL) throws(LaunchdFailure) -> [Self] {
        let folder = bundle.appending(components: "Contents", "Library", "LaunchAgents", directoryHint: .isDirectory)
        let files: [URL]
        do { files = try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? [] } catch {
            throw LaunchdFailure(subject: folder.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
        return try files.filter { file in UTType(filenameExtension: file.pathExtension)?.conforms(to: .propertyList) == true }
            .sorted(using: KeyPathComparator(\.lastPathComponent))
            .map { file throws(LaunchdFailure) in try Self(file, in: bundle) }
    }

    private func ifAlive<Value>(_ body: () throws(Errno) -> Value) throws(LaunchdFailure) -> Value? {
        do throws(Errno) { return try body() } catch  where error == .noSuchProcess { return nil } catch { throw LaunchdFailure(subject: label, reason: .system(error)) }
    }

    private var installed: (executable: FilePath, identifier: String?)? {
        get throws(LaunchdFailure) {
            let subject: String = program.path(percentEncoded: false)
            let executable: FilePath?
            do throws(Errno) {
                executable = try program.ifPresent { () throws(Errno) in FilePath(try program.canonical().path(percentEncoded: false)) }
            } catch {
                throw LaunchdFailure(subject: subject, reason: .system(error))
            }
            guard let executable else { return nil }
            var identifier: String?
            let status = codeStaticIdentifier(at: URL(filePath: executable.string)) { found in identifier = found }
            guard status == errSecSuccess else { throw LaunchdFailure(subject: subject, reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))) }
            return (executable, identifier)
        }
    }

    private func instances(signedAs identifier: String?) throws(LaunchdFailure) -> [ProcessInstance] {
        guard let identifier else { return [] }
        do throws(Errno) { return try ProcessInstance.all(signedAs: identifier) } catch { throw LaunchdFailure(subject: identifier, reason: .system(error)) }
    }

    private func runsInstalledProgram() throws(LaunchdFailure) -> Bool {
        guard let installed = try installed else { return false }
        for instance in try instances(signedAs: installed.identifier) {
            guard try ifAlive({ () throws(Errno) in try instance.executable() }) == installed.executable else { continue }
            do throws(ProcessFailure) {
                if try instance.runsInstalledCode() { return true }
            } catch  where error.reason == .system(.noSuchProcess) {
                continue
            } catch {
                throw LaunchdFailure(subject: label, reason: .process(error))
            }
        }
        return false
    }

    private func terminate() async throws(LaunchdFailure) {
        let running = try instances(signedAs: try installed?.identifier)
        for instance in running { _ = try ifAlive { () throws(Errno) in try instance.signal(SIGTERM) } }
        await withDiscardingTaskGroup { group in
            for instance in running { group.addTask { _ = await instance.exits().first { _ in true } } }
        }
    }

    private static func currentUniqueSignature(for identity: ProgramIdentity) throws(LaunchdFailure) -> Data {
        var unique: Data?
        let status = codeSelfSignature { _, cdhash in unique = cdhash }
        guard status == errSecSuccess, let unique else {
            throw LaunchdFailure(subject: identity.identifier, reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status))))
        }
        return unique
    }

    @concurrent
    package func register(for identity: ProgramIdentity) async throws(LaunchdFailure) {
        let installed = try Self.currentUniqueSignature(for: identity)
        let keys = (plist: ConfigKey("agents.registered.\(label).plist"), program: ConfigKey("agents.registered.\(label).program"))
        let rewritten = identity.settings.bytes(forKey: keys.plist).map(Data.init) != contents
        let replaced = identity.settings.bytes(forKey: keys.program).map(Data.init) != installed
        let running = keepAlive == .always ? Result { () throws(LaunchdFailure) in try runsInstalledProgram() } : .success(true)
        let stopped = running == .success(false)
        let service = SMAppService.agent(plistName: plist.lastPathComponent)
        let restarting = service.status == .enabled && keepAlive == .always && !rewritten && (replaced || stopped)
        let metadata: Logger.Metadata = [
            "label": "\(label, privacy: .public)", "rewritten": .stringConvertible(rewritten), "replaced": .stringConvertible(replaced),
            "stopped": .stringConvertible(stopped), "terminated": .stringConvertible(restarting),
        ]
        if case .failure(let unchecked) = running { Self.logger.notice("launch_agent.check_failed", error: unchecked, metadata: metadata) }
        if restarting {
            Self.logger.info("launch_agent.restart", metadata: metadata)
            try await terminate()
            do { try await Task.sleep(for: throttleInterval) } catch { throw LaunchdFailure(subject: label, reason: .cancelled) }
        }
        let restarted = restarting && Result { () throws(LaunchdFailure) in try runsInstalledProgram() } == .success(true)
        let registered = await Result { () async throws in
            switch service.status {
                case .enabled where !restarted && (rewritten || replaced || stopped):
                    Self.logger.info("launch_agent.reregister", metadata: metadata)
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
            case (.requiresApproval, _): throw LaunchdFailure(subject: label, reason: .awaitsLoginItemApproval)
            case (_, .failure(let error)): throw LaunchdFailure(subject: label, reason: .foundation(error as NSError))
            case (_, .success):
                identity.store(contents, forKey: keys.plist)
                identity.store(installed, forKey: keys.program)
        }
    }
}
