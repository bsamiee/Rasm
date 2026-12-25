internal import Darwin
internal import Files
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ExitCommand: ~Copyable, Sendable {
    let process: ProcessInstance
    private let armed: OwnedFileDescriptor

    public init(_ executable: FilePath, arguments: [String] = []) throws(Errno) {
        let ends = try FileDescriptor.pipe(options: .closeOnExec)
        let reading = OwnedFileDescriptor(ends.readEnd)
        let writing = OwnedFileDescriptor(ends.writeEnd)
        _ = try fileCall { fcntl(writing.descriptor.rawValue, F_SETNOSIGPIPE, 1) }
        process = try ProcessInstance.spawn(executable: "/bin/sh", arguments: ["-c", #"read -r _ || exec "$0" "$@""#, executable.string] + arguments, createSession: true, input: reading.descriptor)
            .process
        armed = writing
    }

    public consuming func cancel() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { unsafe write(armed.descriptor.rawValue, "\n", 1) } }
}
