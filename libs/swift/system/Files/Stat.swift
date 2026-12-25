public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Stat {
    public struct Identity: Hashable, Sendable {
        public let device: DeviceID
        public let inode: Inode
    }

    public var identity: Identity { Identity(device: deviceID, inode: inode) }
}
