import Darwin
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct TerminalSize: Equatable, Sendable {
    package let rows: UInt16
    package let columns: UInt16
    package let pixelWidth: UInt16
    package let pixelHeight: UInt16

    package init(rows: UInt16, columns: UInt16, pixelWidth: UInt16 = 0, pixelHeight: UInt16 = 0) {
        self.rows = rows
        self.columns = columns
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    var winsize: Darwin.winsize {
        Darwin.winsize(ws_row: rows, ws_col: columns, ws_xpixel: pixelWidth, ws_ypixel: pixelHeight)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct Terminal: ~Copyable, Sendable {
    package let primary: FileDescriptor
    package private(set) var secondary: FileDescriptor?
    package let name: FilePath

    package init(size: TerminalSize? = nil) throws(Errno) {
        var primaryFD: Int32 = -1
        var secondaryFD: Int32 = -1
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var windowSize = size?.winsize ?? Darwin.winsize()
        let status: Int32 =
            if size != nil {
                unsafe openpty(&primaryFD, &secondaryFD, &pathBuffer, nil, &windowSize)
            } else {
                unsafe openpty(&primaryFD, &secondaryFD, &pathBuffer, nil, nil)
            }
        guard status == 0 else { throw Errno(rawValue: errno) }
        guard fcntl(primaryFD, F_SETFD, FD_CLOEXEC) == 0, fcntl(secondaryFD, F_SETFD, FD_CLOEXEC) == 0 else {
            let error = Errno(rawValue: errno)
            _ = Darwin.close(primaryFD)
            _ = Darwin.close(secondaryFD)
            throw error
        }
        primary = FileDescriptor(rawValue: primaryFD)
        secondary = FileDescriptor(rawValue: secondaryFD)
        name = FilePath(platformString: pathBuffer)
    }

    deinit {
        _ = Darwin.close(primary.rawValue)
        if let secondary { _ = Darwin.close(secondary.rawValue) }
    }

    package func setSize(_ size: TerminalSize) throws(Errno) {
        var windowSize = size.winsize
        guard unsafe ioctl(primary.rawValue, TIOCSWINSZ, &windowSize) == 0 else { throw Errno(rawValue: errno) }
    }

    package mutating func closeSecondary() throws(Errno) {
        guard let descriptor = secondary.take() else { return }
        guard Darwin.close(descriptor.rawValue) == 0 else { throw Errno(rawValue: errno) }
    }
}
