import CustomDump
import Darwin
import Foundation
import SystemSPI.Quarantine
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SystemSPITests {
    @Test
    func quarantineExtendedAttributeNameMatchesAppleQuarantine() {
        let name = unsafe String(cString: rasm_quarantine_xattr_name_get())
        expectNoDifference(name, "com.apple.quarantine")
    }

    @Test
    func quarantineExtendedAttributeWorksWithPOSIXExtendedAttributeSyscalls() throws {
        let xattrName = unsafe String(cString: rasm_quarantine_xattr_name_get())
        let payload = Array("0081;65000000;Safari;".utf8)
        let folder = FileManager.default.temporaryDirectory.appending(component: "SystemSPITests-\(UUID().uuidString)")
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
        let responsible = rasm_responsibility_pid_get(getpid())
        #expect(responsible > 0)

        errno = 0
        let invalid = rasm_responsibility_pid_get(-1)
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
        expectNoDifference(unsafe rasm_responsibility_spawnattrs_disclaim_set(&attributes, true), 0)
        var flags: Int16 = 0
        expectNoDifference(unsafe posix_spawnattr_getflags(&attributes, &flags), 0)
        #expect(flags & Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) != 0)
        expectNoDifference(unsafe rasm_responsibility_spawnattrs_disclaim_set(&attributes, false), 0)
    }
}
