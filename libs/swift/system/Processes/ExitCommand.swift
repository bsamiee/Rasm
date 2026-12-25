internal import Darwin
internal import Files
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ExitCommand: ~Copyable, Sendable {
    let process: ProcessInstance
    private let armed: OwnedFileDescriptor

    public init(_ executable: FilePath, arguments: [String] = []) throws(Errno) {
        var ends: [2 of CInt] = [-1, -1]
        var span = ends.mutableSpan
        try checkPOSIX(span.withUnsafeMutableBufferPointer { ends in unsafe pipe(ends.baseAddress) == 0 ? 0 : errno })
        let reading = OwnedFileDescriptor(FileDescriptor(rawValue: ends[0]))
        let writing = OwnedFileDescriptor(FileDescriptor(rawValue: ends[1]))
        try reading.descriptor.preventInheritance()
        try writing.descriptor.preventInheritance()
        _ = try fileCall { fcntl(writing.descriptor.rawValue, F_SETNOSIGPIPE, 1) }
        process = try ProcessInstance.spawn(executable: "/bin/sh", arguments: ["-c", #"read -r _ || exec "$0" "$@""#, executable.string] + arguments, createSession: true, input: reading.descriptor)
            .process
        armed = writing
    }

    public consuming func cancel() throws(Errno) { _ = try fileCall(retryingInterrupts: true) { unsafe write(armed.descriptor.rawValue, "\n", 1) } }
}
