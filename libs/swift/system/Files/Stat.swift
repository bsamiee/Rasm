public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct FileIdentity: Hashable, Sendable {
    public let device: DeviceID
    public let inode: Inode
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Stat { public var identity: FileIdentity { FileIdentity(device: deviceID, inode: inode) } }
