internal import AccessibilityControl
internal import Algorithms
internal import Concurrency
internal import Encoding
internal import Foundation
public import Processes
public import Subprocess
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct Shortcuts: Sendable {
    private let options: PlatformOptions

    public init(shutDownWithin grace: Duration) { options = .session(shutDownWithin: grace) }

    public func names(in folder: String? = nil, limit: Int = Configuration.outputByteLimit) async throws(ProcessError) -> [String] {
        let list = command(["list"] + (folder.map { ["--folder-name", $0] } ?? []))
        let output = try await list.output(.string(limit: limit))
        return Array(output.split(separator: "\n").lazy.map { String($0) }.uniqued())
    }

    @discardableResult public func run<Output: OutputProtocol>(
        _ name: String, input: some InputProtocol = .none, output: Output = DiscardedOutput.discarded, type: UTType? = nil
    ) async throws(ProcessError) -> Output.OutputType {
        let format = type.map { ["--output-type", $0.identifier] } ?? []
        return try await command(["run"] + format + ["--", name]).output(output, input: input)
    }

    public func transformSelection(using name: String, limit: Int = Configuration.outputByteLimit) async throws(ApplicationError) {
        do {
            try await AccessibilityClient.withClient { client async throws(any Error) in
                let selection = try await client.focusedSelection()
                let replacement = try await run(name, input: .string(selection.text), output: .string(limit: limit), type: .utf8PlainText)
                try ApplicationError.checkCancellation()
                try ApplicationError.require(!replacement.isEmpty, .invalidReply)
                try ApplicationError.require(await selection.replace(with: .plain(replacement)), .refused)
            }
        } catch where error.isCancellation { throw .cancelled } catch { throw ApplicationError(classifying: error) }
    }

    private func command(_ arguments: [String]) -> Configuration { Configuration(executable: .name("shortcuts"), arguments: Arguments(arguments), platformOptions: options) }
}
