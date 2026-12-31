public import Darwin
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
        let descriptor = try fileCall { posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC) }
        let first = OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
        _ = try fileCall { grantpt(descriptor) }
        _ = try fileCall { unlockpt(descriptor) }
        let path = try FilePath { name, capacity in unsafe ptsname_r(descriptor, &name, capacity) }
        let second = OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: .workingDirectory, .readWrite, options: [.init(rawValue: O_NOCTTY), .closeOnExec]))
        let terminal = second.descriptor.rawValue
        var attributes = termios()
        _ = try fileCall(retryingInterrupts: true) { unsafe tcgetattr(terminal, &attributes) }
        configure(&attributes)
        _ = try fileCall(retryingInterrupts: true) { unsafe tcsetattr(terminal, TCSANOW, &attributes) }
        try Self.resize(first.descriptor, to: size)
        primaryDescriptor = consume first
        secondaryDescriptor = consume second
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

    public func setSize(_ size: Size) throws(Errno) { try Self.resize(primary, to: size) }

    private static func resize(_ primary: FileDescriptor, to size: Size) throws(Errno) {
        var window = winsize(ws_row: size.rows, ws_col: size.columns, ws_xpixel: size.pixelWidth, ws_ypixel: size.pixelHeight)
        _ = try fileCall(retryingInterrupts: true) { unsafe ioctl(primary.rawValue, TIOCSWINSZ, &window) }
    }

    public mutating func closeSecondary() throws(Errno) { try secondaryDescriptor.take()?.close() }
}
