internal import Darwin
internal import Encoding
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Stat {
    public struct Identity: Hashable, Sendable {
        public let device: DeviceID
        public let inode: Inode
    }

    package struct Revision: Equatable, Sendable {
        let identity: Identity
        let size: Int64
        let modified: Duration
    }

    public var identity: Identity { Identity(device: deviceID, inode: inode) }
    public var modified: Duration { Duration(st_mtim) }
    public var modificationDate: Date {
        let (seconds, attoseconds) = modified.components
        return Date(timeIntervalSince1970: TimeInterval(seconds)) + TimeInterval(attoseconds) / 1e18
    }

    package var revision: Revision { Revision(identity: identity, size: size, modified: modified) }

    package var contentVersion: Stat {
        var version = self
        version.st_atim = st_mtim
        return version
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Date {
    var unixDuration: Duration {
        get throws(Errno) {
            _ = try Errno.require(Int64(exactly: timeIntervalSince1970.rounded(.towardZero)), or: .overflow)
            return .seconds(timeIntervalSince1970)
        }
    }
}
