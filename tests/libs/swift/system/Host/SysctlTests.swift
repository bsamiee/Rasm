internal import CustomDump
internal import Darwin
internal import System
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct SysctlTests {
    @Test func givesUpAFactThatNeverFitsTheRoomItAsksFor() {
        var rooms: [Int] = []
        var fact = Sysctl("tests.refuses")
        unsafe fact.query = { _, buffer, size in
            switch unsafe buffer {
            case nil:
                size = 8
                return 0
            case _?:
                rooms.append(size)
                errno = ENOMEM
                return -1
            }
        }
        let failure = #expect(throws: HostError.self) { try fact.string(limit: 64) }
        expectNoDifference(failure, .system(.sysctl("tests.refuses"), .noMemory))
        expectNoDifference(rooms, [8, 16, 32, 64])
    }
}
