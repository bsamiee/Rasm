public import Concurrency
public import Darwin
internal import Encoding
internal import Files
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Terminal: ~Copyable, Sendable {
    @MemberwiseInit(.public) public struct Size: Equatable, Sendable {
        public var rows: UInt16
        public var columns: UInt16
        public var pixelWidth: UInt16 = 0
        public var pixelHeight: UInt16 = 0
    }

    private let primaryDescriptor: OwnedFileDescriptor
    private var secondaryDescriptor: OwnedFileDescriptor?
    public let name: FilePath

    public init(size: Size = Size(rows: 0, columns: 0), configuring configure: (inout termios) -> Void = { _ in }) throws(Errno) {
        let descriptor = try fileCall(retryingInterrupts: true) { posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC | O_CLOFORK) }
        let primary = OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
        _ = try fileCall(retryingInterrupts: true) { grantpt(descriptor) }
        _ = try fileCall(retryingInterrupts: true) { unlockpt(descriptor) }
        let path = try FilePath { name, capacity in unsafe ptsname_r(descriptor, &name, capacity) }
        let secondary = OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: .workingDirectory, .readWrite, options: [.init(rawValue: O_NOCTTY), .closeOnExec]))
        try secondary.descriptor.configureTerminal(configure)
        try primary.descriptor.setTerminalSize(size)
        primaryDescriptor = consume primary
        secondaryDescriptor = consume secondary
        name = path
    }

    public var primary: FileDescriptor { primaryDescriptor.descriptor }

    public var secondary: FileDescriptor? {
        switch secondaryDescriptor {
        case let owner?: owner.descriptor
        case nil: nil
        }
    }

    public var size: Size {
        get throws(Errno) {
            var window = winsize()
            _ = try fileCall(retryingInterrupts: true) { unsafe ioctl(primary.rawValue, TIOCGWINSZ, &window) }
            return Size(rows: window.ws_row, columns: window.ws_col, pixelWidth: window.ws_xpixel, pixelHeight: window.ws_ypixel)
        }
    }

    public func setSize(_ size: Size) throws(Errno) { try primary.setTerminalSize(size) }

    public var attributes: termios { get throws(Errno) { try (secondary ?? primary).terminalAttributes } }

    public func configure(_ change: (inout termios) -> Void) throws(Errno) { try (secondary ?? primary).configureTerminal(change) }

    @discardableResult public mutating func spawn(
        executable: FilePath, arguments: [String] = [], environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false, startSuspended: Bool = false,
        inheriting descriptors: [FileDescriptor] = [], disclaimResponsibility: Bool = false
    ) throws(Errno) -> (process: ProcessInstance, exit: Deferred<ProcessExit, Never>) {
        let streams = try Errno.require(secondary, or: .badFileDescriptor)
        let child = try ProcessInstance.spawn(
            executable: executable, arguments: arguments, environment: environment, workingDirectory: workingDirectory, createSession: createSession, input: streams, output: streams, error: streams,
            startSuspended: startSuspended, inheriting: descriptors, disclaimResponsibility: disclaimResponsibility)
        secondaryDescriptor = nil
        return child
    }

    public mutating func closeSecondary() throws(Errno) { try secondaryDescriptor.take()?.close() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    fileprivate var terminalAttributes: termios {
        get throws(Errno) {
            var value = termios()
            _ = try fileCall(retryingInterrupts: true) { unsafe tcgetattr(rawValue, &value) }
            return value
        }
    }

    fileprivate func configureTerminal(_ change: (inout termios) -> Void) throws(Errno) {
        var value = try terminalAttributes
        change(&value)
        _ = try fileCall(retryingInterrupts: true) { unsafe tcsetattr(rawValue, TCSANOW, &value) }
    }

    fileprivate func setTerminalSize(_ size: Terminal.Size) throws(Errno) {
        var window = winsize(ws_row: size.rows, ws_col: size.columns, ws_xpixel: size.pixelWidth, ws_ypixel: size.pixelHeight)
        _ = try fileCall(retryingInterrupts: true) { unsafe ioctl(rawValue, TIOCSWINSZ, &window) }
    }
}
