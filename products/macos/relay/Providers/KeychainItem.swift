import Encoding
import Foundation
import Processes
import Security
import Subprocess
import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct KeychainItem: Sendable {
    let service: String
    let account: String

    func read() async throws(AccountFailure) -> Data? {
        try await security(["find-generic-password", "-a", account, "-s", service, "-w"]).map { printed in
            let text = printed.hasSuffix("\n") ? printed.dropLast() : printed[...]
            return Hex.decode(text, as: Data.self) ?? Data(text.utf8)
        }
    }

    func write(_ password: Data) async throws(AccountFailure) {
        let arguments = ["add-generic-password", "-U", "-a", account, "-s", service, "-X", Hex.encode(password)]
        let line = arguments.map { argument in "\"" + argument.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\"" }.joined(separator: " ") + "\n"
        _ = if line.utf8.count <= 4032 { try await security(["-i"], input: .string(line)) } else { try await security(Arguments(arguments)) }
    }

    func delete() async throws(AccountFailure) {
        _ = try await security(["delete-generic-password", "-a", account, "-s", service])
    }

    private func security(_ arguments: Arguments, input: some InputProtocol = .none) async throws(AccountFailure) -> String? {
        func code(_ status: OSStatus) -> Int32 { status & 0x00FF_FFFF }
        let invocation = Configuration(
            executable: .path("/usr/bin/security"),
            arguments: arguments,
            environment: .custom([:]),
            workingDirectory: FilePath(URL.homeDirectory.path(percentEncoded: false)),
            platformOptions: .session(shutDownWithin: .seconds(2)),
        )
        do throws(ProcessFailure) {
            return try await invocation.run(input: input, output: .string(limit: 1 << 20), error: .string(limit: 1 << 20), within: .seconds(15)) { _ in }.standardOutput
        } catch {
            return switch error.reason {
                case .exit(.exited(code(errSecItemNotFound)), _): nil
                case .exit(.exited(code(errSecInteractionNotAllowed)), _): throw AccountFailure(subject: "Keychain", reason: .interactionNotAllowed)
                case .cancelled: throw AccountFailure(subject: "Keychain", reason: .cancelled)
                default: throw AccountFailure(subject: "Keychain", reason: .process(ProcessFailure(subject: invocation.executable.description, reason: error.reason)))
            }
        }
    }
}
