private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import HIDDevices
internal import Host
internal import IdentifiedCollections
private import Observation
private import Privacy
private import PrivacyUI
internal import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Devices {

    // --- [PAIRINGS]

    func observeBluetooth(_ access: Access) async {
        let grants = Observations { [Permission.bluetooth: access.permissions[.bluetooth] == .granted].filter(\.value) }
        await grants.removeDuplicates().forEachKeyed { @MainActor [self] _, _ in await followLinks() }
    }

    private func followLinks() async {
        async let accessories: Void = observeNearby()
        async let peripherals: Void = observePeripherals()
        defer { reconcile([]) }
        await BluetoothDevice.linkChanges().prefix { _ in !Task.isCancelled }.forEach { result in reconcile(reading(result) ?? []) }
        _ = await (accessories, peripherals)
    }

    private func reconcile(_ links: [BluetoothDevice]) {
        let current = Set(links.map(\.id))
        let previous = Set(all.compactMap(\.pairing))
        update(where: { row in row.pairing.map { !current.contains($0.id) } == true }, { $0.entry.link(nil) })
        links.filter { !previous.contains($0) }.forEach { receive(.init(Accessory(.bluetooth($0)))) }
    }

    // --- [COMMANDS]

    func forget(_ id: Device.ID) async throws(HostError) {
        let pairing = try HostError.require(all[id: id]?.pairing, or: .absent(.bluetooth))
        try await releasingControls(for: id) { () async throws(HostError) in
            try await pairing.forget(until: .now + timing.connection)
            update(where: { $0.id == id && $0.pairing?.id == pairing.id }) { $0.entry.link(nil) }
        }
    }

    func setConnected(_ connected: Bool, for id: Device.ID) async throws(HostError) {
        let row = try HostError.require(all[id: id], or: .absent(.bluetooth))
        let pairing = try HostError.require(row.pairing, or: .absent(.bluetooth))
        let query = HostQuery.bluetoothDevice(pairing.id)
        try HostError.require(row.canToggleConnection, .unsupported(query))
        let deadline = ContinuousClock.now + timing.connection
        try await releasingControls(for: id) { () async throws(HostError) in
            let live = try await pairing.setConnected(connected, until: deadline)
            try HostError.require(all[id: id]?.pairing?.id == live.id, .superseded(query))
            update(id) { $0.entry.link(live) }
            try await all[id: id]?.entry.audioLink?.routeOutput(for: id, in: self, until: deadline)
        }
    }
}
