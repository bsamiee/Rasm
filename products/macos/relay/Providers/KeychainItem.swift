internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import Processes
internal import Security
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct KeychainItem: Sendable {
    let service: String
    let account: String

    static func userKeychains() async throws(DomainError<AccountReason>) -> [URL] {
        let printed = try await security(["list-keychains", "-d", "user"])
        return printed?.split(whereSeparator: \.isNewline).compactMap { line in
            let path = line.trimmingCharacters(in: .whitespaces)
            guard path.hasPrefix("\"/"), path.hasSuffix("\"") else { return nil }
            return URL(filePath: String(path.dropFirst().dropLast()))
        } ?? []
    }

    func read() async throws(DomainError<AccountReason>) -> Data? {
        try await Self.security(["find-generic-password", "-a", account, "-s", service, "-w"]).map { printed in
            let text = printed.hasSuffix("\n") ? printed.dropLast() : printed[...]
            return Hex.decode(text, as: Data.self) ?? Data(text.utf8)
        }
    }

    func write(_ password: Data, updating: Bool = true) async throws(DomainError<AccountReason>) {
        let arguments = ["add-generic-password"] + (updating ? ["-U"] : []) + ["-a", account, "-s", service, "-X", Hex.encode(password)]
        let line = arguments.map { argument in "\"" + argument.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\"" }.joined(separator: " ") + "\n"
        let result = if line.utf8.count <= 4032 { try await Self.security(["-i"], input: .string(line)) } else { try await Self.security(Arguments(arguments)) }
        guard result != nil else { throw .init(subject: service, reason: .missing) }
    }

    func delete() async throws(DomainError<AccountReason>) { _ = try await Self.security(["delete-generic-password", "-a", account, "-s", service]) }

    private static func security(_ arguments: Arguments, input: some InputProtocol = .none) async throws(DomainError<AccountReason>) -> String? {
        func code(_ status: OSStatus) -> Int32 { status & 0x00FF_FFFF }
        let invocation = Configuration(
            executable: .path("/usr/bin/security"), arguments: arguments, environment: .custom([:]), workingDirectory: URL.homeDirectory.filePath,
            platformOptions: .session(shutDownWithin: .seconds(2)))
        do throws(DomainError<ProcessReason>) {
            return try await invocation.run(
                input: input, output: .string(limit: Configuration.outputByteLimit), error: .string(limit: Configuration.outputByteLimit), within: .seconds(15),
                subject: invocation.executable.description
            ) { _ in }.standardOutput
        } catch {
            return switch error.reason {
            case .exit(.exited(code(errSecItemNotFound)), _): nil
            case .exit(.exited(code(errSecInteractionNotAllowed)), _): throw .init(subject: "Keychain", reason: .interactionNotAllowed)
            case .cancelled: throw .init(subject: "Keychain", reason: .cancelled)
            default: throw .init(subject: "Keychain", reason: .process(error))
            }
        }
    }
}
