internal import Darwin
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Stat {
    public struct Identity: Hashable, Sendable {
        public let device: DeviceID
        public let inode: Inode
    }

    public var identity: Identity { Identity(device: deviceID, inode: inode) }

    package struct Revision: Equatable, Sendable {
        let identity: Identity
        let size: Int64
        let modified: Duration
    }

    package var revision: Revision { Revision(identity: identity, size: size, modified: Duration(st_mtim)) }
}
