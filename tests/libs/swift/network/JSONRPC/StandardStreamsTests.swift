internal import Concurrency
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
            try requests.close()
            let flagsBefore = fcntl(STDIN_FILENO, F_GETFL)
            let file = try isFile ? FileDescriptor.open(FilePath(path), .readWrite, options: .create, permissions: .ownerReadWrite) : nil
            let (answers, answered) = try file.map { file in (file, try file.duplicate()) } ?? FileDescriptor.pipe()
            _ = try answered.duplicate(as: .standardOutput)
            try answered.close()
            try await Server(on: .standardStreams, dialect: .standard) { (request: Request) in
                switch request {
                case .double(let value): .value(value * 2)
                }
            }.run()
            let flagsAfter = fcntl(STDIN_FILENO, F_GETFL)
            expectNoDifference(flagsAfter, flagsBefore)
            try FileDescriptor.standardInput.close()
            try FileDescriptor.standardOutput.close()
            _ = try file?.seek(offset: 0, from: .start)
            let reader = FileHandle(fileDescriptor: answers.rawValue, closeOnDealloc: true)
            let response = try #require(try reader.readToEnd())
            expectNoDifference(try JSONDecoder().decode(JSONValue.self, from: response), answer(1, .integer(42)))
        }
    }

    @Test func cancellationJoinsItsReadsAndLeavesTheModeOfStandardInput() async throws {
        await #expect(processExitsWith: .success) {
            let (requests, requested) = try FileDescriptor.pipe()
            defer { _ = try? requested.close() }
            _ = try requests.duplicate(as: .standardInput)
            try requests.close()
            let (answers, answered) = try FileDescriptor.pipe()
            defer { _ = try? answers.close() }
            _ = try answered.duplicate(as: .standardOutput)
            try answered.close()
            let flagsBefore = fcntl(STDIN_FILENO, F_GETFL)
            let ready = Deferred<Void, Never>()
            let serving = Task {
                try await Server(on: .standardStreams, dialect: .standard, onReady: { ready.resolve() }) { (request: Request) in
                    switch request {
                    case .double(let value): .value(value * 2)
                    }
                }.run()
            }
            try await ready.value()
            serving.cancel()
            try await serving.value
            let flagsAfter = fcntl(STDIN_FILENO, F_GETFL)
            expectNoDifference(flagsAfter, flagsBefore)
        }
    }
}
