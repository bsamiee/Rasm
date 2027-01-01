internal import CustomDump
internal import Darwin
internal import Foundation
internal import System
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

extension Sysctl {
    init(_ name: String, answering values: [String: Data]) {
        self.init(name)
        unsafe query = { name, buffer, size in
            let value = values[name]
            let room = exchange(&size, with: value?.count ?? 0)
            switch unsafe (value, buffer) {
            case (nil, _):
                errno = ENOENT
                return -1
            case (_, .some) where room < size:
                errno = ENOMEM
                return -1
            case (let value?, let buffer?) where !value.isEmpty: _ = unsafe value.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer, count: size))
            default: break
            }
            return 0
        }
    }
}

extension Data {
    init(native value: Int32) { self = Swift.withUnsafeBytes(of: value) { bytes in unsafe Data(bytes) } }
    init(terminated text: String) { self.init((text + "\0").utf8) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SysctlTests {
    @Test(
        arguments: [(Data(terminated: "Mac"), Result.success("Mac")), (Data(), .success("")), (nil, .failure(.system(.sysctl("tests"), .noSuchFileOrDirectory)))]
            as [(Data?, Result<String, HostError>)]) func readsTextToItsEndAndTellsNoneFromNoName(value: Data?, expected: Result<String, HostError>)
    {
        let fact = Sysctl("tests", answering: ["tests": value].compactMapValues(\.self))
        expectNoDifference(Result { () throws(HostError) in try fact.string() }, expected)
    }

    @Test(arguments: [(8, [8]), (16, [8, 16]), (32, [8, 16, 32]), (64, [8, 16, 32, 64]), (65, [8, 16, 32, 64])]) func makesRoomForAValueThatGrowsAsFarAsItsLimit(needed: Int, rooms: [Int]) {
        var offered: [Int] = []
        var fact = Sysctl("tests")
        unsafe fact.query = { _, buffer, size in
            switch unsafe buffer {
            case nil:
                size = 8
                return 0
            case let buffer?:
                offered.append(size)
                _ = unsafe buffer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
                errno = ENOMEM
                return size >= needed ? 0 : -1
            }
        }
        let read = Result { () throws(HostError) in try fact.string(limit: 64) }
        expectNoDifference(offered, rooms)
        expectNoDifference(read, needed > 64 ? .failure(.system(.sysctl("tests"), .noMemory)) : .success(""))
    }

    @Test(arguments: [-1, 9]) func aSuccessfulQueryCannotClaimBytesOutsideItsBuffer(reported: Int) {
        var fact = Sysctl("tests")
        unsafe fact.query = { _, buffer, size in
            size = unsafe buffer == nil ? 8 : reported
            return 0
        }
        #expect(throws: HostError.size(.sysctl("tests"), expected: 8, read: reported)) { try fact.string() }
    }

    @Test func refusesACountOfAnotherSizeOrSign() {
        #expect(throws: HostError.size(.sysctl("tests"), expected: 4, read: 2)) { try Sysctl("tests", answering: ["tests": Data([1, 0])]).count() }
        #expect(throws: HostError.outOfRange(.sysctl("tests"), -3)) { try Sysctl("tests", answering: ["tests": Data(native: -3)]).count() }
    }
}
