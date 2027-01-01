internal import Darwin
internal import Encoding
internal import Files
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ExitCommand: ~Copyable, Sendable {
    let process: ProcessInstance
    private let armed: OwnedFileDescriptor

    public init(_ executable: FilePath, arguments: [String] = []) throws(Errno) {
        let command = try Errno.require(String(validating: executable), or: .illegalByteSequence)
        let ends = try FileDescriptor.pipe(options: [.closeOnExec, .closeOnFork])
        let reading = OwnedFileDescriptor(ends.readEnd)
        let writing = OwnedFileDescriptor(ends.writeEnd)
        _ = try fileCall { fcntl(reading.descriptor.rawValue, F_SETFD, FD_CLOEXEC) }
        try writing.descriptor.suppressBrokenPipeSignal()
        defer { extendLifetime(reading) }
        process = try ProcessInstance.spawn(executable: FilePath(_PATH_BSHELL), arguments: ["-c", #"read -r _ || exec "$0" "$@""#, command] + arguments, createSession: true, input: reading.descriptor)
            .process
        armed = writing
    }

    public consuming func cancel() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { unsafe write(armed.descriptor.rawValue, "\n", MemoryLayout<UInt8>.size) } }
}
