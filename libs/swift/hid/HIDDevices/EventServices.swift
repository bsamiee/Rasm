package import IOKit.hidsystem

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IOHIDEventSystemClient {
    package func services(matching accepts: (IOHIDServiceClient) -> Bool) -> [(id: UInt64?, service: IOHIDServiceClient)]? {
        (IOHIDEventSystemClientCopyServices(self) as? [IOHIDServiceClient])?.compactMap { service in
            accepts(service) ? (IOHIDServiceClientGetRegistryID(service) as? UInt64, service) : nil
        }
    }
}
