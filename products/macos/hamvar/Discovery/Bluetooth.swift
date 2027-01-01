private import AsyncAlgorithms
private import Concurrency
private import Encoding
internal import Foundation
internal import Host
internal import IdentifiedCollections
private import Observation
private import Privacy
internal import Tagged

// --- [PAIRINGS] ------------------------------------------------------------------------

extension Devices {
    func observeBluetooth(_ access: Access) async {
        let permission = Observations { access.status(.bluetooth) }.removeDuplicates()
        await observeLatest(permission) { status in
            switch status {
            case .granted: await self.followLinks()
            default: self.reconcile([])
            }
        }
    }

    private func followLinks() async {
        let discovery = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let advertisements: Void = observeProximity(notifying: discovery.continuation)
        async let batteries: Void = observeBatteries(on: discovery.stream)
        defer { reconcile([]) }
        await BluetoothDevice.linkChanges().prefix { _ in !Task.isCancelled }.forEach { result in
            switch result {
            case .success(let pairings): self.reconcile(pairings)
            case .failure(let error): self.report(error)
            }
        }
        _ = await (advertisements, batteries)
    }

    private func reconcile(_ links: [BluetoothDevice]) {
        let current = Set(links.map(\.id))
        let previous = Set(all.compactMap(\.pairing))
        let absent = all.filter { $0.pairing.map { !current.contains($0.id) } == true }
        absent.forEach { row in update(row.id) { $0.link(nil) } }
        links.filter { !previous.contains($0) }.forEach { pairing in
            let identity = pairing.address.map(Device.Identity.address) ?? .pairing(pairing.id)
            var row = identify([identity], kind: pairing.kind, name: pairing.name, model: pairing.model)
            row.link(pairing)
            publish(row)
        }
    }

    // --- [COMMANDS]

    func forget(_ id: Device.ID) async throws(HostError) {
        let pairing = try HostError.require(all[id: id]?.pairing, or: .absent(.bluetooth))
        try await releasingControls(for: id) { () async throws(HostError) in
            try await pairing.forget(until: .now + timing.connection)
            switch all[id: id]?.pairing {
            case let current? where current.id == pairing.id: update(id) { $0.link(nil) }
            default: break
            }
        }
    }

    func setConnected(_ connected: Bool, for id: Device.ID) async throws(HostError) {
        let row = try HostError.require(all[id: id], or: .absent(.bluetooth))
        let pairing = try HostError.require(row.pairing, or: .absent(.bluetooth))
        let query = HostQuery.bluetoothDevice(pairing.id)
        try HostError.require(row.canSetConnected(connected), .unsupported(query))
        let deadline = ContinuousClock.now + timing.connection
        try await releasingControls(for: id, when: !connected) { () async throws(HostError) in
            let live = try await pairing.setConnected(connected, until: deadline)
            try HostError.require(all[id: id]?.pairing?.id == live.id, .superseded(query))
            update(id) { $0.link(live) }
            switch all[id: id]?.pairing {
            case let output? where row.kind.isAudio && output.isConnected: try await routeOutput(to: output, for: id, until: deadline)
            default: break
            }
        }
    }
}

extension Device {
    fileprivate mutating func link(_ current: BluetoothDevice?) {
        output = current?.isConnected == true && current?.id == pairing?.id ? output : nil
        pairing = current
    }
}

nonisolated extension BluetoothDevice {
    fileprivate var model: Device.Model? { .init(vendorID: vendorID.map(UInt32.init), productID: productID.map(UInt32.init)) }

    fileprivate var kind: Device.Kind {
        switch classification.kind {
        case .phone: .phone
        case .watch: .watch
        case .headset, .headphones: .headphones
        case .speaker: .speaker
        case .keyboard, .keyboardAndPointing: .keyboard
        case .pointing: .mouse
        case .gamepad, .joystick: .controller
        default: .other
        }
    }
}
