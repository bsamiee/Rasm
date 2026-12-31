internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Files

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Departure: CaseIterable { case drained, unread, stopped, cancelled }

private func open(_ path: FilePath) throws -> OwnedFileDescriptor { OwnedFileDescriptor(try FileDescriptor.open(path, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite)) }

private func next(_ chunks: ThrowingStream<Data, Errno>) async -> Result<Data?, Errno> {
    var iterator = chunks.makeAsyncIterator()
    return await Result { () async throws(Errno) in try await iterator.next() }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct FileDescriptorTests {

    // --- [LOCKING]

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

    @Test(arguments: [false, true]) func aClosedFileImmediatelyReleasesItsLock(contended: Bool) async throws {
        let path = try TemporaryFolder.current.path.appending("lock")
        let first = try open(path)
        let holder = contended ? first.descriptor : nil
        try await holder?.lock(.exclusive)
        let waiter = Task.immediate {
            let file = try open(path)
            try await file.descriptor.lock(.exclusive)
            try file.close()
        }
        try first.close()
        try await waiter.value
        let next = try open(path)
        #expect(try next.descriptor.tryLock(.exclusive))
    }

    @Test func waitersTakeALockOneAtATime() async throws {
        let path = try TemporaryFolder.current.path.appending("count")
        try Data("0".utf8).write(to: path.url)
        let owner = try open(path)
        try await owner.descriptor.lock(.exclusive)
        let contenders = 0..<24
        let executor = ManualExecutor()
        defer { executor.release() }
        try await withThrowingTaskGroup { group in
            contenders.forEach { _ in
                group.addTask(executorPreference: executor) {
                    let file = try open(path)
                    try await file.descriptor.lock(.exclusive)
                    let probe = try open(path)
                    #expect(try !probe.descriptor.tryLock(.exclusive))
                    let held = try #require(Int(String(contentsOf: path.url, encoding: .utf8)))
                    try Data(String(held + 1).utf8).write(to: path.url)
                    try file.close()
                }
            }
            executor.runUntilIdle()
            executor.release()
            try owner.descriptor.unlock()
            try await group.waitForAll()
        }
        #expect(try String(contentsOf: path.url, encoding: .utf8) == String(contenders.count))
    }

    @Test func anAlreadyCancelledWaiterLeavesAFreeLockFree() async throws {
        let path = try TemporaryFolder.current.path.appending("cancelled")
        let waiter = try open(path)
        defer { extendLifetime(waiter) }
        let descriptor = waiter.descriptor
        await #expect(throws: Errno.canceled) {
            try await Task {
                Task.cancelCurrent()
                try await descriptor.lock(.exclusive)
            }.value
        }
        let other = try open(path)
        #expect(try other.descriptor.tryLock(.exclusive))
    }

    // --- [CONTENT]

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

    @Test(arguments: [FileDescriptor.Flush.full, .barrier]) func aFlushItsDeviceLacksFallsBackToASynchronization(flush: FileDescriptor.Flush) throws {
        let device = try open("/dev/null")
        defer { extendLifetime(device) }
        try FileDescriptor.synchronize([device.descriptor], flush)
    }

    @Test func aFlushRefusedForAnotherReasonIsAFailure() throws {
        let pipe = try OwnedPipe()
        defer { pipe.close() }
        #expect(throws: Errno.badFileDescriptor) { try FileDescriptor.synchronize([pipe.writer], .full) }
    }

    // --- [CALLS]

    @Test(arguments: [(true, EINTR, 3, .success(7)), (false, EINTR, 1, .failure(.interrupted)), (true, EIO, 1, .failure(.ioError))] as [(Bool, CInt, Int, Result<Int, Errno>)])
    func anInterruptedCallAloneRunsAgainOnRequest(retries: Bool, code: CInt, calls: Int, expected: Result<Int, Errno>) {
        var made = 0
        let answer = Result { () throws(Errno) in
            try fileCall(retryingInterrupts: retries) {
                made += 1
                errno = code
                return made < 3 ? -1 : 7
            }
        }
        expectNoDifference(answer, expected)
        #expect(made == calls)
    }

    @Test(arguments: [true, false]) func suppressingTheBrokenPipeSignalOnADuplicateOutlivesIt(socket: Bool) async {
        await #expect(processExitsWith: .success) { [socket] in
            var ends: [CInt] = [-1, -1]
            _ = try fileCall { unsafe socket ? socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) : pipe(&ends) }
            let (reader, writer) = (FileDescriptor(rawValue: ends[0]), FileDescriptor(rawValue: ends[1]))
            let duplicate = try writer.duplicate(minimum: 0)
            try duplicate.descriptor.suppressBrokenPipeSignal()
            try duplicate.close()
            #expect(try fileCall { fcntl(writer.rawValue, F_GETNOSIGPIPE) } == 1)
            try reader.close()
            #expect(throws: Errno.brokenPipe) { try writer.writeAll([UInt8(7)]) }
            try writer.close()
        }
    }

    // --- [DEMAND]

    @Test(arguments: [0, O_NONBLOCK]) func aBorrowedDescriptorKeepsItsModeAndReadsOnAfterACancelledPull(mode: CInt) async throws {
        let pipe = try OwnedPipe()
        let flags = try fileCall { fcntl(pipe.reader.rawValue, F_GETFL) } | mode
        _ = try fileCall { fcntl(pipe.reader.rawValue, F_SETFL, flags) }
        let chunks = pipe.reader.chunks(ofSize: 1)
        let executor = ManualExecutor()
        let pending = Task(executorPreference: executor) { await next(chunks) }
        executor.runUntilIdle()
        pending.cancel()
        executor.release()
        let cancelled = await pending.value
        #expect(cancelled == .success(nil))
        #expect(fcntl(pipe.reader.rawValue, F_GETFL) == flags)
        try pipe.send("7")
        let byte = await next(pipe.reader.chunks(ofSize: 1))
        #expect(byte == .success(Data("7".utf8)))
    }

    @Test(arguments: [false, true]) func anOverlappingPullIsRefusedAndLeavesTheFirstPending(cancelsFirst: Bool) async throws {
        let pipe = try OwnedPipe()
        let reader = try ChunkReader(pipe: pipe.takeReader())
        let executor = ManualExecutor()
        let first = Task(executorPreference: executor) { await next(reader.chunks) }
        defer {
            first.cancel()
            executor.release()
            _ = await first.value
            await reader.close()
        }
        executor.runUntilIdle()
        let rival = await next(reader.chunks)
        #expect(rival == .failure(.invalidArgument))
        let cancelled = await Task {
            Task.cancelCurrent()
            return await next(reader.chunks)
        }.value
        #expect(cancelled == .success(nil))
        let answering: () throws -> Void = cancelsFirst ? first.cancel : { try pipe.send("7") }
        try answering()
        executor.release()
        let answer = await first.value
        #expect(answer == .success(cancelsFirst ? nil : Data("7".utf8)))
        #expect(!reader.exhausted)
    }

    // --- [ENDING]

    @Test(
        arguments: [
            (-1, .success(1), [], nil, .ioError), (0, .success(1), [], nil, nil), (5, .success(1), [5, 3, 2], [5, 4, 3, 2, 1], nil), (5, .success(0), [5, 3], [5, 4], nil),
            (5, .failure(.wouldBlock), [5, 3], [5, 4], nil), (5, .failure(.ioError), [5, 3], [5, 4], .ioError), (5, .success(-1), [5, 3], [5, 4], .ioError), (5, .success(4), [5, 3], [5, 4], .ioError)
        ] as [(Int, Result<Int, Errno>, [Int], [UInt8]?, Errno?)]) func shortReadsStopAtTheQueuedBoundaryAndKeepAnyPrefix(
            queued: Int, subsequent: Result<Int, Errno>, requests: [Int], bytes: [UInt8]?, failure: Errno?
        )
    {
        var sizes: [Int] = []
        let result = unsafe ChunkReader.drain(queued) { buffer throws(Errno) in
            let room = unsafe buffer.count
            sizes.append(room)
            let count = try sizes.count == 2 ? subsequent.get() : 2
            (0..<max(0, min(count, room))).forEach { index in unsafe buffer[index] = UInt8(room - index) }
            return count
        }
        expectNoDifference(sizes, requests)
        expectNoDifference(result.tail, bytes.map { Data($0) })
        expectNoDifference(result.failure, failure)
    }

    @Test func theLastByteIsNoEndUntilTheNextPull() async throws {
        let pipe = try OwnedPipe()
        let reader = try ChunkReader(input: pipe.takeReader())
        try pipe.send("7")
        try pipe.closeWriter()
        let byte = await next(reader.chunks)
        #expect(byte == .success(Data("7".utf8)))
        #expect(!reader.exhausted)
        let ending = await next(reader.chunks)
        #expect(ending == .success(nil))
        await reader.close()
        #expect(reader.exhausted)
    }

    @Test(arguments: Departure.allCases) fileprivate func finishingReadsWhatIsQueuedAndOnlyACleanPullProvesTheEnd(departure: Departure) async throws {
        let pipe = try OwnedPipe()
        let reader = try ChunkReader(pipe: pipe.takeReader())
        try pipe.send("queued")
        reader.finish()
        _ = await reader.closed?.wait()
        let queued = await next(reader.chunks)
        #expect(queued == .success(Data("queued".utf8)))
        switch departure {
        case .unread: ()
        case .drained: _ = await next(reader.chunks)
        case .stopped:
            reader.stop()
            _ = await next(reader.chunks)
        case .cancelled:
            _ = await Task {
                Task.cancelCurrent()
                return await next(reader.chunks)
            }.value
        }
        await reader.close()
        #expect(reader.exhausted == (departure == .drained))
    }

    @Test func aFailureOutlivesTheCloseAndFollowsTheBytesReadBeforeIt() async throws {
        let pipe = try OwnedPipe()
        let reader = try ChunkReader(pipe: pipe.takeReader())
        reader.finish { _ in (Data("tail".utf8), .ioError) }
        _ = await reader.closed?.wait()
        await reader.close()
        let pulls = [await next(reader.chunks), await next(reader.chunks), await next(reader.chunks)]
        expectNoDifference(pulls, [.success(Data("tail".utf8)), .failure(.ioError), .success(nil)])
        #expect(!reader.exhausted)
    }

    @Test func cancellationAfterTheReaderClaimedAnErrorPreservesIt() async throws {
        let pipe = try OwnedPipe()
        let reader = try ChunkReader(pipe: pipe.takeReader())
        let executor = ManualExecutor()
        let waiting = Task(executorPreference: executor) { await next(reader.chunks) }
        executor.runUntilIdle()
        reader.finish(throwing: .ioError)
        _ = await reader.closed?.wait()
        waiting.cancel()
        executor.release()
        #expect(await waiting.value == .failure(.ioError))
        #expect(await next(reader.chunks) == .success(nil))
        #expect(!reader.exhausted)
    }

    @Test func closingWaitsForARunningReadAndLeavesTheNextOwnerOfItsNumberOpen() async {
        await #expect(processExitsWith: .success) {
            let pipe = try OwnedPipe()
            let owned = try pipe.reader.duplicate(minimum: 128)
            let number = owned.descriptor.rawValue
            let reader = try ChunkReader(pipe: owned)
            let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
            let reads = Atomic(0)
            reader.finish { _ in
                entered.resolve()
                _ = release.wait()
                return (nil, nil)
            }
            reader.finish { _ in
                reads.add(1, ordering: .relaxed)
                return (nil, nil)
            }
            _ = await entered.wait()
            let closing = Task.immediate { await reader.close() }
            #expect(reader.closed?.isResolved == false)
            release.resolve()
            await closing.value
            #expect(reads.load(ordering: .relaxed) == 0)
            let successor = try pipe.writer.duplicate(minimum: number)
            #expect(successor.descriptor.rawValue == number)
            await reader.close()
            #expect(fcntl(number, F_GETFD) >= 0)
        }
    }
}
