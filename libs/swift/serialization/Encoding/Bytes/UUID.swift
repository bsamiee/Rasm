public import CoreFoundation
public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UUID {
    public init(_ bytes: CFUUIDBytes) {
        self.init(
            uuid: (
                bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3, bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7, bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11, bytes.byte12,
                bytes.byte13, bytes.byte14, bytes.byte15
            ))
    }

    public init(_ identifier: CFUUID) { self.init(CFUUIDGetUUIDBytes(identifier)) }

    public var cfUUID: CFUUID? {
        let bytes = uuid
        return CFUUIDCreateWithBytes(nil, bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7, bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15)
    }
}
