import Encoding
import Files
package import Foundation
import Processes
import Security
import System
import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

package struct LaunchAgent: Sendable {
    package enum KeepAlive: Decodable, Sendable {
        case demand
        case always
        case conditions

        package init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            self = try value.decodeIfMatching(Bool.self).map { kept in kept ? .always : .demand } ?? (value.decode([String: JSONValue].self).isEmpty ? .demand : .conditions)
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
    package let plist: URL
    package let contents: Data
    package let keepAlive: KeepAlive
    package let exitTimeOut: Duration?
    package let throttleInterval: Duration
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchAgent {
    init(_ plist: URL, in bundle: URL) throws(RuntimeFailure) {
        let path = plist.path(percentEncoded: false)
        let contents: Data
        let declared: Declaration
        do {
            contents = try Data(contentsOf: plist)
            declared = try PropertyListDecoder().decode(Declaration.self, from: contents)
        } catch {
            throw RuntimeFailure(subject: path, reason: .foundation(error as NSError))
        }
        let stated = declared.bundleProgram.map { program in bundle.appending(path: program) } ?? (declared.program ?? declared.arguments?.first).map { program in URL(filePath: program) }
        guard let program = stated else { throw RuntimeFailure(subject: path, reason: .noExecutable) }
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

    private var installed: (executable: FilePath, identifier: String?)? {
        get throws(RuntimeFailure) {
            let subject: String = program.path(percentEncoded: false)
            let executable: FilePath?
            do throws(Errno) {
                executable = try program.ifPresent { () throws(Errno) in FilePath(try program.canonical().path(percentEncoded: false)) }
            } catch {
                throw RuntimeFailure(subject: subject, reason: .system(error))
            }
            guard let executable else { return nil }
            var (code, information): (SecStaticCode?, CFDictionary?) = (nil, nil)
            let created: OSStatus = unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], &code)
            let read: OSStatus = code.map { (code: SecStaticCode) -> OSStatus in unsafe SecCodeCopySigningInformation(code, [], &information) } ?? created
            guard read == errSecSuccess else { throw RuntimeFailure(subject: subject, reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(read)))) }
            let fields: [CFString: CFTypeRef] = information as? [CFString: CFTypeRef] ?? [:]
            return (executable, fields[kSecCodeInfoIdentifier] as? String)
        }
    }

    func instances() throws(RuntimeFailure) -> [ProcessInstance] {
        guard let identifier = try installed?.identifier else { return [] }
        do throws(Errno) {
            return try ProcessInstance.all(signedAs: identifier)
        } catch {
            throw RuntimeFailure(subject: identifier, reason: .system(error))
        }
    }

    package func runsInstalledProgram() throws(RuntimeFailure) -> Bool {
        guard let executable = try installed?.executable else { return false }
        return try instances().map { instance throws(RuntimeFailure) -> Bool in
            do throws(ProcessFailure) {
                let running: FilePath
                do throws(Errno) { running = try instance.executable() } catch { throw ProcessFailure(subject: instance.rawValue, reason: .system(error)) }
                guard running == executable else { return false }
                return try instance.runsInstalledCode()
            } catch  where error.reason == .system(.noSuchProcess) {
                return false
            } catch {
                throw RuntimeFailure(subject: label, reason: .process(error))
            }
        }
        .contains(true)
    }

    package static func declared(in bundle: URL) throws(RuntimeFailure) -> [Self] {
        let folder = bundle.appending(components: "Contents", "Library", "LaunchAgents", directoryHint: .isDirectory)
        let files: [URL]
        do { files = try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? [] } catch {
            throw RuntimeFailure(subject: folder.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
        return try files.filter { file in UTType(filenameExtension: file.pathExtension)?.conforms(to: .propertyList) == true }
            .sorted(using: KeyPathComparator(\.lastPathComponent))
            .map { file throws(RuntimeFailure) in try Self(file, in: bundle) }
    }

    package func terminate() async throws(RuntimeFailure) {
        let running = try instances()
        for instance in running {
            do throws(Errno) { try instance.signal(SIGTERM) } catch  where error == .noSuchProcess { continue } catch {
                throw RuntimeFailure(subject: label, reason: .system(error))
            }
        }
        await withDiscardingTaskGroup { group in
            for instance in running { group.addTask { for await _ in instance.exits() {} } }
        }
    }
}

