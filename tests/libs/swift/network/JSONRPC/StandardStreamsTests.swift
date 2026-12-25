internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Request: Decodable, Sendable { case double(Int) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct StandardStreamsTests {
    @Test(arguments: [true, false]) func answersARequestPipedInBeforeItsEndIntoAPipeOrAFile(isFile: Bool) async throws {
        let path = try TemporaryFolder.current.url.appending(component: "answers").path(percentEncoded: false)
        await #expect(processExitsWith: .success) { [isFile, path = path as String] in
            let (requests, requested) = try FileDescriptor.pipe()
            _ = try requested.writeAll(#"{"jsonrpc":"2.0","id":1,"method":"double","params":{"_0":21}}"#.utf8)
            try requested.close()
            _ = try requests.duplicate(as: .standardInput)
            let file = try isFile ? FileDescriptor.open(FilePath(path), .readWrite, options: .create, permissions: .ownerReadWrite) : nil
            let (answers, answered) = try file.map { file in (file, file) } ?? FileDescriptor.pipe()
            _ = try answered.duplicate(as: .standardOutput)
            try await Server(on: .standardStreams, dialect: .standard) { (request: Request) async throws in
                try await Task.sleep(for: .milliseconds(20))
                return switch request {
                case .double(let value): .value(value * 2)
                }
            }.run()
            _ = try file?.seek(offset: 0, from: .start)
            var answer = Data(count: 1 << 10)
            answer.count = try unsafe answer.withUnsafeMutableBytes { bytes in try unsafe answers.read(into: bytes) }
            expectNoDifference(try JSONDecoder().decode([String: JSONValue].self, from: answer)["result"], .integer(42))
        }
    }
}
