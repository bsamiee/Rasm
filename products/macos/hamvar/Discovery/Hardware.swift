private import Concurrency
private import Encoding
internal import Foundation
internal import HIDDevices
private import Host
internal import IdentifiedCollections
internal import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Devices {
    func listen(to connection: HIDConnection) async throws(DeviceError) {
        try await connection.monitorHIDPP(
            request: timing.request, enumeration: timing.connection, onFailure: { @MainActor [self] error in session?.report(error) },
            onDevice: { @MainActor [self] device, slot async throws(DeviceError) in
                let observation = try await DeviceInventory<Device.ID>.Observation(
                    device, slot: slot, services: attached[connection.attachment.id] ?? [], categories: Self.categories, timeout: timing.request, retries: timing.retries
                ) { session?.report($0) }
                receive(observation)
            },
            onEvent: { @MainActor [self] event in
                let target = event.notification?.target ?? event.target
                let owners = all.filter { row in target != nil && row.hardware?.device.target == target }
                owners.forEach { row in events.yield((row.id, event)) }
                let charge = event.notification?.kind.battery
                update(where: { row in target != nil && charge != nil && row.hardware?.device.target == target }, { row in inventory.record(event, in: &row.entry) })
                let expired = event.expiredTargets.filter { target in all.contains { $0.entry.hardware?.device.target == target } }
                expired.forEach { withdraw(connection.attachment.id, position: $0.position) }
            })
    }

    // --- [COMMANDS]

    func release(_ id: Device.ID) async {
        await withTaskCancellationShield {
            await session?.input.release(id)
            await session?.motion.release(id)
        }
    }

    func releasingControls<Failure: Error>(for id: Device.ID, during operation: () async throws(Failure) -> Void) async throws(Failure) {
        update(id) { $0.entry.hardware?.switching = true }
        defer { update(id) { $0.entry.hardware?.switching = false } }
        await release(id)
        try await operation()
    }

    func selectHost(_ host: HIDPP.Host, for id: Device.ID) async throws(DeviceError) {
        let device = try DeviceError.require(all[id: id]?.hidpp, or: .staleTarget)
        try DeviceError.require(host.target == device.target, .staleTarget)
        try DeviceError.require(all[id: id]?.hosts?.current != host.index, .conflict)
        try await releasingControls(for: id) { () async throws(DeviceError) in
            try DeviceError.require(all[id: id]?.hardware?.device.target == device.target, .staleTarget)
            let hosts = try await device.switchHost(to: host, timeout: timing.request)
            try DeviceError.require(hosts == nil || all[id: id]?.hardware?.device.target == device.target, .staleTarget)
            let confirmed = hosts ?? all[id: id]?.hosts
            update(id) { $0.entry.hardware?.hosts = confirmed }
            try DeviceError.require(hosts.map { $0.current == host.index } != false, .conflict)
        }
    }

    func setOnboard(_ setting: HIDPP.Onboard.Change, for device: Device) async throws(DeviceError) {
        let id = device.id
        let prior = try DeviceError.require(device.onboard, or: .unsupportedRoute)
        let current = try DeviceError.require(all[id: id]?.hidpp, or: .staleTarget)
        let selection = try await current.write(HIDPP.onboardSelection, setting, expecting: prior, until: .now + timing.request).selection
        try DeviceError.require(all[id: id]?.hidpp?.target == current.target, .staleTarget)
        update(id) { $0.entry.hardware?.onboard = selection.state }
        try selection.failure?.raise()
    }
}
