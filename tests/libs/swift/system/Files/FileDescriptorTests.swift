internal import CustomDump
internal import Files
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func open(_ path: FilePath) throws -> OwnedFileDescriptor { OwnedFileDescriptor(try FileDescriptor.open(path, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct FileDescriptorTests {
    @Test func aLockIsRefusedWhileAnotherDescriptorHoldsIt() throws {
        let path = try TemporaryFolder.current.path.appending("lock")
        let holder = try open(path)
        let other = try open(path)
        #expect(try holder.descriptor.tryLock(.exclusive))
        #expect(try !other.descriptor.tryLock(.shared))
        try holder.descriptor.unlock()
        #expect(try other.descriptor.tryLock(.shared))
        #expect(try holder.descriptor.tryLock(.shared))
    }

    @Test func aClosedFileIsFreeAtOnceWhetherItsLockWasWaitedForOrNot() async throws {
        let path = try TemporaryFolder.current.path.appending("lock")
        let refused = Mutex(0)
        let next = { @Sendable in
            let file = try open(path)
            refused.withLock { count in count += (try? file.descriptor.tryLock(.exclusive)) == true ? 0 : 1 }
        }
        let first = try open(path)
        try await first.descriptor.lock(.exclusive)
        let waiter = Task.immediate {
            let file = try open(path)
            try await file.descriptor.lock(.exclusive)
            try file.close()
            try next()
        }
        try first.close()
        try await waiter.value
        let free = try open(path)
        try await free.descriptor.lock(.exclusive)
        try free.close()
        try next()
        expectNoDifference(refused.withLock(\.self), 0)
    }

    @Test func waitersTakeALockOneAtATime() async throws {
        let path = try TemporaryFolder.current.path.appending("count")
        try Data("0".utf8).write(to: path.url)
        try await withThrowingTaskGroup { group in
            (0..<24).forEach { _ in
                group.addTask {
                    let file = try open(path)
                    try await file.descriptor.lock(.exclusive)
                    let held = try Int(String(contentsOf: path.url, encoding: .utf8)) ?? 0
                    await Task.yield()
                    try Data(String(held + 1).utf8).write(to: path.url)
                    try file.close()
                }
            }
            try await group.waitForAll()
        }
        #expect(try String(contentsOf: path.url, encoding: .utf8) == "24")
    }

    @Test(
        arguments: [(2, 3, .success("cde")), (4, 9, .success("e")), (5, 1, .success("")), (0, 0, .success("")), (0, -1, .failure(.invalidArgument)), (-1, 1, .failure(.invalidArgument))]
            as [(Int64, Int, Result<String, Errno>)]) func readsWhatTheRangeHoldsAndRefusesANegativeOne(offset: Int64, length: Int, text: Result<String, Errno>) throws
    {
        let path = try TemporaryFolder.current.path.appending("letters")
        try Data("abcde".utf8).write(to: path.url)
        let file = try open(path)
        let read = Result { () throws(Errno) in try file.descriptor.readData(fromAbsoluteOffset: offset, length: length) }
        #expect(read.map { data in String(decoding: data, as: UTF8.self) } == text)
    }

    @Test func extendedAttributesReadBackAndEndWithTheirRemoval() throws {
        let path = try TemporaryFolder.current.path.appending("attributed")
        let file = try open(path)
        let values = ["user.empty": Data(), "user.long": Data(repeating: 7, count: 300)]
        try values.forEach { name, value in try file.descriptor.setExtendedAttribute(name, to: value) }
        #expect(try file.descriptor.extendedAttributeNames().filter { name in name.hasPrefix("user.") }.sorted() == values.keys.sorted())
        #expect(try values.filter { name, value in try file.descriptor.extendedAttribute(name) != value } == [:])
        try (0..<2).forEach { _ in try file.descriptor.setExtendedAttribute("user.long", to: nil) }
        #expect(try file.descriptor.extendedAttribute("user.long") == nil)
    }

    @Test(arguments: [(true, 7), (false, nil)]) func anInterruptedCallRunsAgainOnRequestAlone(retries: Bool, answer: Int?) {
        var remaining = 2
        let result = Result { () throws(Errno) in
            try fileCall(retryingInterrupts: retries) {
                remaining -= 1
                errno = EINTR
                return remaining < 0 ? 7 : -1
            }
        }
        let expected: Result<Int, Errno> = answer.map(Result.success) ?? .failure(.interrupted)
        expectNoDifference(result, expected)
    }
}
