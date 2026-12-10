internal import Darwin
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package struct Terminal: ~Copyable, Sendable {
    // --- [MODELS]

    package struct Size: Equatable, Sendable {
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

    // --- [LIFECYCLE]

    package let primary: FileDescriptor
    package private(set) var secondary: FileDescriptor?
    package let name: FilePath

    package init(size: Size? = nil) throws(Errno) {
        var primaryFD: Int32 = -1
        var secondaryFD: Int32 = -1
        var windowSize = size?.winsize ?? Darwin.winsize()
        let path: FilePath = try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) in
            guard let base = buffer.baseAddress else { throw .ioError }
            unsafe buffer.initialize(repeating: 0)
            let status =
                switch size {
                    case .some: unsafe openpty(&primaryFD, &secondaryFD, base, nil, &windowSize)
                    case .none: unsafe openpty(&primaryFD, &secondaryFD, base, nil, nil)
                }
            guard status == 0 else { throw Errno(rawValue: errno) }
            return unsafe FilePath(platformString: base)
        }
        let first = OwnedDescriptor(primaryFD)
        let second = OwnedDescriptor(secondaryFD)
        try first.setCloseOnExec()
        try second.setCloseOnExec()
        primary = first.take()
        secondary = second.take()
        name = path
    }

    deinit {
        _ = Darwin.close(primary.rawValue)
        _ = secondary.map { descriptor in Darwin.close(descriptor.rawValue) }
    }

    package func setSize(_ size: Size) throws(Errno) {
        var windowSize = size.winsize
        guard unsafe ioctl(primary.rawValue, TIOCSWINSZ, &windowSize) == 0 else { throw Errno(rawValue: errno) }
    }

    package mutating func closeSecondary() throws(Errno) {
        guard let descriptor = secondary.take() else { return }
        guard Darwin.close(descriptor.rawValue) == 0 else { throw Errno(rawValue: errno) }
    }
}
