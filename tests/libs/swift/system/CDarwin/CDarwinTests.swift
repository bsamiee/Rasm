internal import CDarwin.IOMessage
internal import CDarwin.Quarantine
internal import CustomDump
internal import Darwin
internal import Foundation
internal import Testing
internal import TestingSupport

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct CDarwinTests {
    @Test(arguments: [
        (.canSleep, 0xE000_0270), (.willNotSleep, 0xE000_0290), (.willSleep, 0xE000_0280), (.willPowerOn, 0xE000_0320), (.hasPoweredOn, 0xE000_0300)
    ] as [(IOSystemPowerMessage, UInt32)]) func ioSystemPowerMessagesMatchTheSDKWireValues(message: IOSystemPowerMessage, rawValue: UInt32) {
        #expect(message.rawValue == rawValue)
        #expect(IOSystemPowerMessage(rawValue: rawValue) == message)
    }

    @Test func quarantineExtendedAttributeNameMatchesAppleQuarantine() throws {
        let name = try unsafe String(cString: #require(quarantineExtendedAttributeName()))
        expectNoDifference(name, "com.apple.quarantine")
    }

    @Test(.temporaryDirectory) func quarantineExtendedAttributeWorksWithPOSIXExtendedAttributeSyscalls() throws {
        let xattrName = try unsafe String(cString: #require(quarantineExtendedAttributeName()))
        let payload = Array("0081;65000000;Safari;".utf8)
        let fileURL = try #require(TemporaryDirectory.current).appending(component: "probe.bin")
        let created = FileManager.default.createFile(atPath: fileURL.path(percentEncoded: false), contents: Data([0x01]))
        try #require(created)
        let path = fileURL.path(percentEncoded: false)

        let setStatus = payload.withUnsafeBytes { bytes in unsafe setxattr(path, xattrName, bytes.baseAddress, bytes.count, 0, 0) }
        expectNoDifference(setStatus, 0)

        var readBuffer = [UInt8](repeating: 0, count: 64)
        let readSize = readBuffer.withUnsafeMutableBytes { bytes in unsafe getxattr(path, xattrName, bytes.baseAddress, bytes.count, 0, 0) }
        expectNoDifference(readSize, payload.count)
        expectNoDifference(Array(readBuffer.prefix(readSize)), payload)

        let removeStatus = unsafe removexattr(path, xattrName, 0)
        expectNoDifference(removeStatus, 0)
    }

    @Test func responsibilityPIDResolvesCurrentProcessAndRejectsInvalidPID() {
        let responsible = responsibility_get_pid_responsible_for_pid(getpid())
        #expect(responsible > 0)

        errno = 0
        let invalid = responsibility_get_pid_responsible_for_pid(-1)
        let failureErrno = errno
        #expect(invalid <= 0)
        #expect(failureErrno > 0)
    }

    @Test func spawnAttributesDisclaimUpdatesPosixSpawnAttributesAndPreservesFlags() throws {
        var attributes: posix_spawnattr_t?
        let initialized = unsafe posix_spawnattr_init(&attributes) == 0
        try #require(initialized)
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }

        expectNoDifference(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)), 0)
        expectNoDifference(unsafe responsibility_spawnattrs_setdisclaim(&attributes, 1), 0)
        var flags: Int16 = 0
        expectNoDifference(unsafe posix_spawnattr_getflags(&attributes, &flags), 0)
        #expect(flags & Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) != 0)
        expectNoDifference(unsafe responsibility_spawnattrs_setdisclaim(&attributes, 0), 0)
    }
}
