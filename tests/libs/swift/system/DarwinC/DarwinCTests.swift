import CustomDump
import Darwin
import DarwinC
import Foundation
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct DarwinCTests {
    @Test
    func ioSystemPowerMessageCasesAreDistinctAndRoundTrip() {
        let messages: [IOSystemPowerMessage] = [.canSleep, .willNotSleep, .willSleep, .willPowerOn, .hasPoweredOn]
        expectNoDifference(Set(messages.map(\.rawValue)).count, messages.count)
        for message in messages {
            expectNoDifference(IOSystemPowerMessage(rawValue: message.rawValue), message)
        }
    }

    @Test
    func quarantineExtendedAttributeNameMatchesAppleQuarantine() throws {
        let name = try unsafe String(cString: #require(quarantineExtendedAttributeName()))
        expectNoDifference(name, "com.apple.quarantine")
    }

    @Test
    func quarantineExtendedAttributeWorksWithPOSIXExtendedAttributeSyscalls() throws {
        let xattrName = try unsafe String(cString: #require(quarantineExtendedAttributeName()))
        let payload = Array("0081;65000000;Safari;".utf8)
        let folder = FileManager.default.temporaryDirectory.appending(component: "DarwinCTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileURL = folder.appending(component: "probe.bin")
        let created = FileManager.default.createFile(atPath: fileURL.path(percentEncoded: false), contents: Data([0x01]))
        try #require(created)
        let path = fileURL.path(percentEncoded: false)

        let setStatus = payload.withUnsafeBytes { bytes in
            unsafe setxattr(path, xattrName, bytes.baseAddress, bytes.count, 0, 0)
        }
        expectNoDifference(setStatus, 0)

        var readBuffer = [UInt8](repeating: 0, count: 64)
        let readSize = readBuffer.withUnsafeMutableBytes { bytes in
            unsafe getxattr(path, xattrName, bytes.baseAddress, bytes.count, 0, 0)
        }
        expectNoDifference(readSize, payload.count)
        expectNoDifference(Array(readBuffer.prefix(readSize)), payload)

        let removeStatus = unsafe removexattr(path, xattrName, 0)
        expectNoDifference(removeStatus, 0)
    }

    @Test
    func responsibilityPIDResolvesCurrentProcessAndRejectsInvalidPID() {
        let responsible = responsiblePID(for: getpid())
        #expect(responsible > 0)

        errno = 0
        let invalid = responsiblePID(for: -1)
        let failureErrno = errno
        #expect(invalid <= 0)
        #expect(failureErrno > 0)
    }

    @Test
    func spawnAttributesDisclaimUpdatesPosixSpawnAttributesAndPreservesFlags() throws {
        var attributes: posix_spawnattr_t?
        let initialized = unsafe posix_spawnattr_init(&attributes) == 0
        try #require(initialized)
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }

        expectNoDifference(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)), 0)
        expectNoDifference(unsafe setSpawnAttributesDisclaim(&attributes, disclaim: true), 0)
        var flags: Int16 = 0
        expectNoDifference(unsafe posix_spawnattr_getflags(&attributes, &flags), 0)
        #expect(flags & Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) != 0)
        expectNoDifference(unsafe setSpawnAttributesDisclaim(&attributes, disclaim: false), 0)
    }
}
