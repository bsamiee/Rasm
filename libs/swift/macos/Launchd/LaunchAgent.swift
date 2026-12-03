import CAutomation
import Configuration
import Encoding
import Files
package import Foundation
import Logging
import Processes
import ServiceManagement
import System
import Telemetry
import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) { self.stringValue = stringValue }

    init?(intValue _: Int) { nil }
}

package struct LaunchAgent: Sendable {
    enum KeepAlive: Decodable, Sendable {
        case demand
        case always
        case conditions

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let kept = try value.decodeIfMatching(Bool.self) {
                self = kept ? .always : .demand
                return
            }
            let fields = try decoder.container(keyedBy: AnyCodingKey.self)
            self = fields.allKeys.isEmpty ? .demand : .conditions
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

    package let label: String
    let program: URL
    let plist: URL
    let contents: Data
    let keepAlive: KeepAlive
    package let exitTimeOut: Duration?
    let throttleInterval: Duration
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

    private func instances() throws(LaunchdFailure) -> [ProcessInstance] {
        guard let identifier = try installed?.identifier else { return [] }
        do throws(Errno) {
            return try ProcessInstance.all(signedAs: identifier)
        } catch {
            throw LaunchdFailure(subject: identifier, reason: .system(error))
        }
    }

    private func runsInstalledProgram() throws(LaunchdFailure) -> Bool {
        guard let executable = try installed?.executable else { return false }
        for instance in try instances() {
            do throws(Errno) {
                guard try instance.executable() == executable else { continue }
            } catch  where error == .noSuchProcess {
                continue
            } catch {
                throw LaunchdFailure(subject: label, reason: .system(error))
            }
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
        let running = try instances()
        for instance in running {
            do throws(Errno) { try instance.signal(SIGTERM) } catch  where error == .noSuchProcess { continue } catch {
                throw LaunchdFailure(subject: label, reason: .system(error))
            }
        }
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
    package func register() async throws(LaunchdFailure) {
        let identity = ProgramIdentity.current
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
        let again = service.status == .enabled && !restarted && (rewritten || replaced || stopped)
        let registered = await Result { () async throws in
            if again {
                Self.logger.info("launch_agent.reregister", metadata: metadata)
                try await service.unregister()
            }
            if again || [.notRegistered, .notFound].contains(service.status) { try service.register() }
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
