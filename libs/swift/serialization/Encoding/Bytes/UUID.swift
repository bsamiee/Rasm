public import CoreFoundation
public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UUID { public init(_ identifier: CFUUID) { self.init(uuid: unsafe unsafeBitCast(CFUUIDGetUUIDBytes(identifier), to: uuid_t.self)) } }
