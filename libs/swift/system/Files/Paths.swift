import CoreServices
import Encoding
package import Foundation
import Synchronization
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct Quarantine: CustomStringConvertible, Encodable, Hashable, Sendable {
    package let type: String?
    package let agentName: String?
    package let agentBundleIdentifier: String?
    package let timeStamp: Date?

    package var description: String {
        let facts: [String?] = [
            type,
            agentName.map { (agent: String) -> String in "by \(agent)" },
            agentBundleIdentifier.map { (identifier: String) -> String in "(\(identifier))" },
            timeStamp.map { (stamp: Date) -> String in "at \(stamp.formatted(.iso8601))" },
        ]
        return facts.compactMap(\.self).joined(separator: " ")
    }
}

extension Quarantine {
    package init(_ properties: [String: Any]) {
        self.init(
            type: properties[kLSQuarantineTypeKey as String] as? String,
            agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            agentBundleIdentifier: properties[kLSQuarantineAgentBundleIdentifierKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class Copying: Sendable {
    static let queue = DispatchQueue(label: String(reflecting: Copying.self), attributes: .concurrent)

    let progress: ProgressManager
    let cancelled = Atomic<Bool>(false)
    let finished = Atomic<UInt64>(0)
    let failure = Mutex<(path: String?, error: Errno)?>(nil)

    init(progress: ProgressManager) {
        self.progress = progress
    }

    func copy(_ source: FilePath, to destination: FilePath, flags: Int32) throws(FileFailure) {
        guard let state = unsafe copyfile_state_alloc() else { throw FileFailure(file: URL(filePath: source.string), reason: .filesystem(Errno(rawValue: errno))) }
        let callback: Int32 = unsafe copyfile_state_set(
            state,
            UInt32(COPYFILE_STATE_STATUS_CB),
            unsafeBitCast(
                { (what: Int32, stage: Int32, state: copyfile_state_t?, source: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, context: UnsafeMutableRawPointer?) -> Int32 in
                    var copied: off_t = 0
                    let read: Int32 = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                    let error = Errno(rawValue: errno)
                    guard let context = unsafe context else { return COPYFILE_QUIT }
                    let copying: Copying = unsafe Unmanaged<Copying>.fromOpaque(context).takeUnretainedValue()
                    switch (copying.cancelled.load(ordering: .relaxed), what, stage, read) {
                        case (true, _, _, _): return COPYFILE_QUIT
                        case (false, _, COPYFILE_ERR, _), (false, _, _, -1):
                            let path: String? = unsafe source.map { (source: UnsafePointer<CChar>) -> String in unsafe String(cString: source) }
                            copying.failure.withLock { (failure: inout (path: String?, error: Errno)?) -> Void in failure = failure ?? (path: path, error: error) }
                            return COPYFILE_QUIT
                        case (false, COPYFILE_COPY_DATA, COPYFILE_PROGRESS, _):
                            copying.progress.completedByteCount = copying.finished.load(ordering: .relaxed) + UInt64(copied)
                            return COPYFILE_CONTINUE
                        case (false, COPYFILE_RECURSE_FILE, COPYFILE_FINISH, _):
                            copying.progress.completedByteCount = copying.finished.add(UInt64(copied), ordering: .relaxed).newValue
                            copying.progress.completedFileCount += 1
                            return COPYFILE_CONTINUE
                        case (false, _, _, _): return COPYFILE_CONTINUE
                    }
                } as copyfile_callback_t,
                to: UnsafeRawPointer.self,
            ),
        )
        let context: Int32 = unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque())
        let copied: Int32 =
            if callback == 0, context == 0 {
                unsafe source.withPlatformString { (from: UnsafePointer<CChar>) -> Int32 in
                    unsafe destination.withPlatformString { (to: UnsafePointer<CChar>) -> Int32 in unsafe copyfile(from, to, state, UInt32(bitPattern: flags)) }
                }
            } else {
                -1
            }
        let error = Errno(rawValue: errno)
        let freed: Int32 = unsafe copyfile_state_free(state)
        let closing = Errno(rawValue: errno)
        let recorded: (path: String?, error: Errno)? = failure.withLock { (recorded: inout (path: String?, error: Errno)?) -> (path: String?, error: Errno)? in recorded }
        let failed: (path: String, cause: Errno)? =
            switch (copied, cancelled.load(ordering: .relaxed), recorded) {
                case (0..., _, _): nil
                case (_, true, _): (path: source.string, cause: .canceled)
                case (_, false, let recorded?): (path: recorded.path ?? source.string, cause: recorded.error)
                case (_, false, nil): (path: source.string, cause: error)
            }
        switch (failed, freed) {
            case (nil, 0): return
            case (let failed?, 0): throw FileFailure(file: URL(filePath: failed.path), reason: .filesystem(failed.cause))
            case (nil, _): throw FileFailure(file: URL(filePath: destination.string), reason: .filesystem(closing))
            case (let failed?, _): throw FileFailure(file: URL(filePath: failed.path), reason: .filesystem(AggregateError(first: failed.cause, remaining: [closing])))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    package func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do {
            return try read()
        } catch {
            return switch error as any Error {
                case CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, .noSuchFileOrDirectory as Errno: nil
                default: throw error
            }
        }
    }

    package func canonical() throws(Errno) -> URL {
        guard let resolved = unsafe realpath(path(percentEncoded: false), nil) else { throw Errno(rawValue: errno) }
        defer { unsafe free(resolved) }
        return URL(filePath: unsafe String(cString: resolved))
    }
}

extension FilePath {
    // --- [IDENTITY]

    package init(inode: Inode, fileSystemOf path: FilePath) throws(Errno) {
        var fileSystem = statfs()
        let stated: Int32 = unsafe path.withPlatformString { (path: UnsafePointer<CChar>) -> Int32 in unsafe statfs(path, &fileSystem) }
        guard stated == 0 else { throw Errno(rawValue: errno) }
        let size = Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: size)
        guard unsafe fsgetpath(&buffer, size, &fileSystem.f_fsid, inode.rawValue) != -1 else { throw Errno(rawValue: errno) }
        self.init(platformString: buffer)
    }

    // --- [TRANSFER]

    package func rename(to destination: FilePath, relativeTo directory: FileDescriptor? = nil, destinationRelativeTo destinationDirectory: FileDescriptor? = nil, flags: Int32 = 0) throws(Errno) {
        let renamed: Int32 = unsafe withPlatformString { (source: UnsafePointer<CChar>) -> Int32 in
            unsafe destination.withPlatformString { (target: UnsafePointer<CChar>) -> Int32 in
                unsafe renameatx_np(directory?.rawValue ?? AT_FDCWD, source, (destinationDirectory ?? directory)?.rawValue ?? AT_FDCWD, target, UInt32(bitPattern: flags))
            }
        }
        guard renamed == 0 else { throw Errno(rawValue: errno) }
    }

    @concurrent
    package func copy(to destination: FilePath, flags: Int32, progress: consuming Subprogress) async throws(FileFailure) {
        let copying = Copying(progress: progress.start(totalCount: nil))
        try await withTaskExecutorPreference(Copying.queue) { () async throws(FileFailure) -> Void in
            try await withTaskCancellationHandler { () async throws(FileFailure) -> Void in
                try copying.copy(self, to: destination, flags: flags)
            } onCancel: {
                copying.cancelled.store(true, ordering: .relaxed)
            }
        }
    }
}

extension FileDescriptor {
    // --- [ENTRIES]

    package static func open(
        _ path: FilePath,
        relativeTo directory: FileDescriptor,
        _ mode: AccessMode,
        options: OpenOptions = OpenOptions(),
        permissions: FilePermissions? = nil,
    ) throws(Errno) -> FileDescriptor {
        let descriptor: Int32 = unsafe path.withPlatformString { (path: UnsafePointer<CChar>) -> Int32 in
            unsafe openat(directory.rawValue, path, mode.rawValue | options.rawValue, permissions?.rawValue ?? 0)
        }
        guard descriptor != -1 else { throw Errno(rawValue: errno) }
        return FileDescriptor(rawValue: descriptor)
    }

    // --- [TRANSFER]

    package func clone(to destination: FilePath, relativeTo directory: FileDescriptor? = nil, flags: Int32 = 0) throws(Errno) {
        let cloned: Int32 = unsafe destination.withPlatformString { (path: UnsafePointer<CChar>) -> Int32 in
            unsafe fclonefileat(rawValue, directory?.rawValue ?? AT_FDCWD, path, UInt32(bitPattern: flags))
        }
        guard cloned == 0 else { throw Errno(rawValue: errno) }
    }

    // --- [EXTENDED_ATTRIBUTES]

    package func extendedAttribute(_ name: String, options: Int32 = 0) throws(Errno) -> Data? {
        do throws(Errno) {
            let size: Int = unsafe fgetxattr(rawValue, name, nil, 0, 0, options)
            guard size != -1 else { throw Errno(rawValue: errno) }
            var value = Data(count: size)
            let read: Int = unsafe value.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int in unsafe fgetxattr(rawValue, name, buffer.baseAddress, size, 0, options) }
            guard read != -1 else { throw Errno(rawValue: errno) }
            return value.prefix(read)
        } catch  where error == .attributeNotFound {
            return nil
        }
    }

    package func extendedAttributeNames(options: Int32 = 0) throws(Errno) -> [String] {
        let size: Int = flistxattr(rawValue, nil, 0, options)
        guard size != -1 else { throw Errno(rawValue: errno) }
        var names = [CChar](repeating: 0, count: size)
        let read: Int = unsafe flistxattr(rawValue, &names, size, options)
        guard read != -1 else { throw Errno(rawValue: errno) }
        return names.prefix(read).split(separator: 0).map { (name: ArraySlice<CChar>) -> String in String(decoding: name.map(UInt8.init(bitPattern:)), as: UTF8.self) }
    }

    package func setExtendedAttribute(_ name: String, to value: Data?, options: Int32 = 0) throws(Errno) {
        let status: Int32 =
            switch value {
                case let value?: unsafe value.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int32 in unsafe fsetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options) }
                case nil: unsafe fremovexattr(rawValue, name, options)
            }
        guard status == -1 else { return }
        let error = Errno(rawValue: errno)
        guard value == nil, error == .attributeNotFound else { throw error }
    }
}

extension Collection<FileDescriptor> {
    package func synchronize(_ command: Int32) throws(Errno) {
        let devices: [DeviceID] = try map { (descriptor: FileDescriptor) throws(Errno) -> DeviceID in try descriptor.stat().deviceID }
        let barriers: [DeviceID: FileDescriptor] = Dictionary(zip(devices, self), uniquingKeysWith: { (_: FileDescriptor, last: FileDescriptor) -> FileDescriptor in last })
        let issued = Set(barriers.values)
        for descriptor in self where !issued.contains(descriptor) {
            guard fsync(descriptor.rawValue) == 0 else { throw Errno(rawValue: errno) }
        }
        for descriptor in barriers.values {
            guard fcntl(descriptor.rawValue, command) != -1 else { throw Errno(rawValue: errno) }
        }
    }
}

extension Thread {
    package static func withIOPolicy<Value, Failure: Error>(_ type: Int32, _ policy: Int32, _ body: () throws(Failure) -> Value) throws(Errno) -> Result<Value, Failure> {
        let previous: Int32 = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard previous != -1, setiopolicy_np(type, IOPOL_SCOPE_THREAD, policy) == 0 else { throw Errno(rawValue: errno) }
        let outcome: Result<Value, Failure> = Result(catching: body)
        guard setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) == 0 else { throw Errno(rawValue: errno) }
        return outcome
    }
}
