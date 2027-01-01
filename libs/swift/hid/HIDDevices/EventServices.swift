private import Concurrency
private import CoreFoundation
private import Encoding
package import IOKit.hidsystem

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IOHIDEventSystemClient {
    package func services(matching accepts: (IOHIDServiceClient) -> Bool = { _ in true }) -> [(id: UInt64?, service: IOHIDServiceClient)]? {
        (IOHIDEventSystemClientCopyServices(self) as? [IOHIDServiceClient])?.compactMap { service in
            let id: UInt64? = RegistryEntry.integer(IOHIDServiceClientGetRegistryID(service))
            return accepts(service) ? (id == 0 ? nil : id, service) : nil
        }
    }
}

extension HIDDiscovery {
    public func serviceIDs(for attachment: Attachment) throws(DeviceError) -> Set<UInt64> {
        try DeviceError.checkCancellation()
        _ = try watch.presence(of: attachment, exclusive: false)
        let device = try DeviceError.require(RegistryEntry.Device(matching: attachment.registryID), or: .closed)
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        defer { extendLifetime(client) }
        let ids = Result { () throws(DeviceError) in
            let services = try DeviceError.require(client.services(), or: .inputLost)
            let candidates = Dictionary(grouping: services, by: \.id)
            return try device.descendants { candidates[$0]?.count == 1 }
        }
        try DeviceError.require(device.isAttached, .closed)
        _ = try watch.presence(of: attachment, exclusive: false)
        try DeviceError.checkCancellation()
        return try ids.get()
    }
}
