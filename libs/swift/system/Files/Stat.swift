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

    public struct Revision: Hashable, Sendable {
        public let identity: Identity
        public let size: Int64
        public let modified: Duration
    }

    public var identity: Identity { Identity(device: deviceID, inode: inode) }
    public var modified: Duration { Duration(st_mtim) }
    public var modificationDate: Date { Date(timeIntervalSince1970: TimeInterval(st_mtim.tv_sec)) + Duration.nanoseconds(st_mtim.tv_nsec) / .seconds(1) }

    public var revision: Revision { Revision(identity: identity, size: size, modified: modified) }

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
