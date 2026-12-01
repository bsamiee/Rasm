import CasePathsCore
import Configuration
package import Encoding
package import Foundation
import Privacy
import SPI
import Security
package import System
package import Telemetry

// --- [MODELS] --------------------------------------------------------------------------

package struct Program: Sendable {
    package static let current = Self()

    package let identity: ProgramIdentity
    package let state: URL

    private init() {
        let identifier = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let name = identifier.split(separator: ".").last.map { component in String(component) } ?? identifier
        let stored = MutableInMemoryProvider(name: identifier, initialValues: [:])
        let providers: [any ConfigProvider] = [EnvironmentVariablesProvider().prefixKeys(with: ConfigKey([name])), stored]
        let unrecognized = UnrecognizedSettings(raw: ConfigReader(providers: providers))
        let settings = ConfigReader(providers: providers, accessReporter: unrecognized)
        let logs: URL =
            settings.string(forKey: "output.dir").map { (path: String) -> URL in
                URL(filePath: path, directoryHint: .isDirectory).appending(components: name, "logs", directoryHint: .isDirectory)
            }
            ?? URL.libraryDirectory.appending(components: "Logs", identifier, directoryHint: .isDirectory)
        state =
            settings.string(forKey: "state.dir").map { (path: String) -> URL in URL(filePath: path, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: identifier, directoryHint: .isDirectory)
        identity = ProgramIdentity(
            identifier: identifier,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            logs: logs,
            settings: settings,
            stored: stored,
            unrecognized: unrecognized,
        )
        stored.setValues(identity.preferences.mapValues(Optional.some))
    }

    var signature: (requirement: Data, unique: Data) {
        get throws(LaunchdFailure) {
            var running: SecCode?
            var code: SecStaticCode?
            var designated: SecRequirement?
            var requirement: CFData?
            var information: CFDictionary?
            let copied: OSStatus = unsafe SecCodeCopySelf([], &running)
            let located: OSStatus = running.map { (running: SecCode) -> OSStatus in unsafe SecCodeCopyStaticCode(running, [], &code) } ?? errSecSuccess
            let designatedRead: OSStatus = code.map { (code: SecStaticCode) -> OSStatus in unsafe SecCodeCopyDesignatedRequirement(code, [], &designated) } ?? errSecSuccess
            let encoded: OSStatus = designated.map { (designated: SecRequirement) -> OSStatus in unsafe SecRequirementCopyData(designated, [], &requirement) } ?? errSecSuccess
            let informed: OSStatus = code.map { (code: SecStaticCode) -> OSStatus in unsafe SecCodeCopySigningInformation(code, [], &information) } ?? errSecSuccess
            let statuses: [OSStatus] = [copied, located, designatedRead, encoded, informed]
            let status: OSStatus = statuses.first { (status: OSStatus) -> Bool in status != errSecSuccess } ?? errSecSuccess
            let fields: [CFString: CFTypeRef] = information as? [CFString: CFTypeRef] ?? [:]
            guard status == errSecSuccess, let requirement, let unique = fields[kSecCodeInfoUnique] as? Data else {
                throw LaunchdFailure(subject: identity.identifier, reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status == errSecSuccess ? errSecCSUnsigned : status))))
            }
            return (requirement as Data, unique)
        }
    }

    package func require() throws(AggregateError<LaunchdFailure>) {
        let missing = Grant.allCases.filter { grant in !grant.isHeld(asking: false) }
        guard !missing.isEmpty else { return }
        let signed = Result { () throws(LaunchdFailure) in try signature.requirement }.aggregated(\.self)
        let requirement: Data? = responsiblePID(getpid()) == getpid() ? signed[case: \.success] : nil
        for grant in missing {
            let requested: ConfigKey = ["grants", "requested", grant.rawValue]
            guard let requirement, identity.settings.bytes(forKey: requested).map(Data.init) != requirement else { continue }
            _ = grant.isHeld(asking: true)
            identity.store(requirement, forKey: requested)
        }
        let checked = AggregateError.traverse(missing) { grant in
            Result { () throws(PrivacyFailure) in try grant.check() }.aggregated { (failure: PrivacyFailure) -> LaunchdFailure in LaunchdFailure(subject: grant.rawValue, reason: .privacy(failure)) }
        }
        _ = try AggregateError.combine(signed, checked).get()
    }

    package func disclaimResponsibility() throws(Errno) {
        func check(_ status: Int32) throws(Errno) { if status != 0 { throw Errno(rawValue: status) } }
        guard responsiblePID(getpid()) != getpid() else { return }
        guard let executable = Bundle.main.executablePath else { throw .noSuchFileOrDirectory }
        var attributes: posix_spawnattr_t?
        try check(unsafe posix_spawnattr_init(&attributes))
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
        try check(unsafe disclaim(&attributes, true))
        try check(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)))
        try check(unsafe posix_spawn(nil, executable, nil, &attributes, CommandLine.unsafeArgv, environ))
    }
}
