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
        let descriptor = try fileCall { posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC) }
        let first = OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
        _ = try fileCall { grantpt(descriptor) }
        _ = try fileCall { unlockpt(descriptor) }
        let path: FilePath = try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) in
            switch buffer.baseAddress {
            case nil: throw .ioError
            case let base?:
                switch unsafe ptsname_r(descriptor, base, buffer.count) {
                case 0: return unsafe FilePath(platformString: base)
                case let code where code > 0: throw Errno(rawValue: code)
                default: throw Errno(rawValue: errno)
                }
            }
        }
        let second = OwnedFileDescriptor(try FileDescriptor.open(path, relativeTo: FileDescriptor(rawValue: AT_FDCWD), .readWrite, options: [.init(rawValue: O_NOCTTY), .closeOnExec]))
        switch attributes {
        case var value?: _ = try fileCall { unsafe tcsetattr(second.descriptor.rawValue, TCSANOW, &value) }
        case nil: ()
        }
        switch size {
        case let value?:
            var window = value.winsize
            _ = try fileCall { unsafe ioctl(second.descriptor.rawValue, TIOCSWINSZ, &window) }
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
            _ = try fileCall { unsafe ioctl(primary.rawValue, TIOCGWINSZ, &value) }
            return Size(rows: value.ws_row, columns: value.ws_col, pixelWidth: value.ws_xpixel, pixelHeight: value.ws_ypixel)
        }
    }

    public func setSize(_ size: Size) throws(Errno) {
        var windowSize = size.winsize
        _ = try fileCall { unsafe ioctl(primary.rawValue, TIOCSWINSZ, &windowSize) }
    }

    public mutating func closeSecondary() throws(Errno) {
        switch secondary.take() {
        case let descriptor?: try descriptor.closeTyped()
        case nil: ()
        }
    }
}
