public import CoreFoundation
public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UUID {
    package init(high: UInt64, low: UInt64) { self.init(uuid: unsafe unsafeBitCast((high.bigEndian, low.bigEndian), to: uuid_t.self)) }

    public init(_ bytes: CFUUIDBytes) { self.init(uuid: unsafe unsafeBitCast(bytes, to: uuid_t.self)) }

    public init(_ identifier: CFUUID) { self.init(CFUUIDGetUUIDBytes(identifier)) }

    public var cfUUID: CFUUID? { CFUUIDCreateFromUUIDBytes(nil, unsafe unsafeBitCast(uuid, to: CFUUIDBytes.self)) }
}
