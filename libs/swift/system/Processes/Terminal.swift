public import Darwin
internal import Files
public import System

// --- [SERVICES] ------------------------------------------------------------------------

public struct Terminal: ~Copyable, Sendable {
    // --- [MODELS]

    public struct Size: Equatable, Sendable {
        public let rows: UInt16
        public let columns: UInt16
        public let pixelWidth: UInt16
        public let pixelHeight: UInt16

        public init(rows: UInt16, columns: UInt16, pixelWidth: UInt16 = 0, pixelHeight: UInt16 = 0) {
            self.rows = rows
            self.columns = columns
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
        }

        var winsize: Darwin.winsize { Darwin.winsize(ws_row: rows, ws_col: columns, ws_xpixel: pixelWidth, ws_ypixel: pixelHeight) }
    }

    // --- [LIFECYCLE]

    public let primary: FileDescriptor
    public private(set) var secondary: FileDescriptor?
    public let name: FilePath

    public init(size: Size? = nil, attributes: termios? = nil) throws(Errno) {
        let descriptor = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        let first =
            switch descriptor {
            case 0...: OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
            default: throw Errno(rawValue: errno)
            }
        try Self.check(grantpt(descriptor))
        try Self.check(unlockpt(descriptor))
        let path: FilePath = try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) in
            switch buffer.baseAddress {
            case nil: throw .ioError
            case let base?:
                try Self.checkPOSIX(unsafe ptsname_r(descriptor, base, buffer.count))
                return unsafe FilePath(platformString: base)
            }
        }
        let second = OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: FileDescriptor(rawValue: AT_FDCWD), .readWrite, options: [.init(rawValue: O_NOCTTY), .closeOnExec]))
        switch attributes {
        case var value?: try Self.check(unsafe tcsetattr(second.descriptor.rawValue, TCSANOW, &value))
        case nil: ()
        }
        switch size {
        case let value?:
            var window = value.winsize
            try Self.check(unsafe ioctl(second.descriptor.rawValue, TIOCSWINSZ, &window))
        case nil: ()
        }
        primary = first.intoRaw()
        secondary = second.intoRaw()
        name = path
    }

    deinit {
        _ = Darwin.close(primary.rawValue)
        switch secondary {
        case let descriptor?: _ = Darwin.close(descriptor.rawValue)
        case nil: ()
        }
    }

    public var size: Size {
        get throws(Errno) {
            var value = Darwin.winsize()
            try Self.check(unsafe ioctl(primary.rawValue, TIOCGWINSZ, &value))
            return Size(rows: value.ws_row, columns: value.ws_col, pixelWidth: value.ws_xpixel, pixelHeight: value.ws_ypixel)
        }
    }

    public func setSize(_ size: Size) throws(Errno) {
        var windowSize = size.winsize
        try Self.check(unsafe ioctl(primary.rawValue, TIOCSWINSZ, &windowSize))
    }

    public mutating func closeSecondary() throws(Errno) {
        switch secondary.take() {
        case let descriptor?: try descriptor.closeTyped()
        case nil: ()
        }
    }

    private static func check(_ status: Int32) throws(Errno) {
        let outcome: Result<Void, Errno> = status == 0 ? .success(()) : .failure(Errno(rawValue: errno))
        try outcome.get()
    }

    private static func checkPOSIX(_ status: Int32) throws(Errno) {
        let outcome: Result<Void, Errno> =
            switch status {
            case 0: .success(())
            case 1...: .failure(Errno(rawValue: status))
            default: .failure(Errno(rawValue: errno))
            }
        try outcome.get()
    }
}
