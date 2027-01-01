private import AsyncAlgorithms
private import Concurrency
private import Encoding
internal import Foundation
internal import HIDDevices
internal import IdentifiedCollections
internal import Tagged

// --- [HARDWARE] ------------------------------------------------------------------------

extension Devices {
    func listen(to connection: HIDConnection, stream: some AsyncSequence<HIDConnection.Event, DeviceError> & Sendable) async throws(DeviceError) {
        let endpoint = try await connection.hidpp(until: .now + timing.request)
        switch endpoint {
        case .direct(let device): try await install(device, on: connection)
        case .receiver(let receiver):
            switch receiver.kind {
            case .unifying: do { try await receiver.observeLinks(until: .now + timing.request, restorationTimeout: timing.request) } catch { report(error) }
            case .bolt, .lightspeed: break
            }
            try await refresh(receiver, on: connection)
        }
        try await stream.forEach { event async throws(DeviceError) in
            try DeviceError.checkCancellation()
            let decoded = if case .report(_, _, let notice) = event.input { notice } else { Optional<HIDPP.Event>.none }
            let target = decoded?.target ?? event.target
            let owner = target.flatMap { target in self.all.first { $0.hardware?.device.target == target }?.id }
            switch owner {
            case let id?:
                self.events.yield((id, event))
                switch decoded?.kind {
                case .battery(let status):
                    let sample = Battery(status, receivedAt: event.receivedAt)
                    self.update(id) { $0.receive([sample].compactMap(\.self), from: .hidpp) }
                default: break
                }
            case nil: break
            }
            let attachment = connection.attachment.id
            let expired = event.expiredTargets.filter { target in self.all.contains { $0.hardware?.device.target == target } }
            expired.forEach { self.withdraw(attachment, position: $0.position) }
            switch (endpoint, decoded?.kind) {
            case (.receiver(let receiver), .link(let position, let state, _)) where state != .offline:
                switch self.all.first(where: { $0.interfaces[attachment]?.position == position }) {
                case nil: try await self.refresh(receiver, on: connection, position: position)
                case .some: break
                }
            case (.receiver(let receiver), .wireless) where !expired.isEmpty: try await self.refresh(receiver, on: connection, position: target?.position)
            case (.direct, .wireless) where !expired.isEmpty:
                switch try await connection.hidpp(until: .now + self.timing.request) {
                case .direct(let device): try await self.install(device, on: connection)
                case .receiver: throw .staleTarget
                }
            default: break
            }
        }
    }

    private func refresh(_ receiver: HIDPP.Receiver, on connection: HIDConnection, position: UInt8? = nil) async throws(DeviceError) {
        let slots = try await receiver.slots(until: .now + timing.connection)
        let selected = slots.filter { position == nil || position == $0.position }
        try await selected.async.forEach { slot async throws(DeviceError) in
            try DeviceError.checkCancellation()
            switch (slot.occupancy, slot.pairing) {
            case (.paired, _) where slot.link != .offline:
                do throws(DeviceError) {
                    let device = try await receiver.device(in: slot, until: .now + self.timing.request)
                    try await self.install(device, on: connection, slot: slot)
                } catch .staleTarget { self.withdraw(connection.attachment.id, position: slot.position) } catch { self.report(error) }
            case (.unknown, .failure(let error)): self.report(error)
            default: break
            }
        }
    }

    private func install(_ device: HIDPP.Device, on connection: HIDConnection, slot: HIDPP.Slot? = nil) async throws(DeviceError) {
        func feature<Value: Sendable>(_ read: (ContinuousClock.Instant) async throws(DeviceError) -> Value) async throws(DeviceError) -> Value? {
            try DeviceError.checkCancellation()
            func attempt() async -> Result<Value, DeviceError> { await Result { () async throws(DeviceError) in try await read(.now + timing.request) } }
            let result =
                switch await attempt() {
                case .failure(.unanswered), .failure(.deadline): await attempt()
                case let result: result
                }
            switch result {
            case .failure(.staleTarget), .failure(.cancelled), .failure(.closed), .failure(.accessChanged), .failure(.inputLost): return try result.get()
            default: return featureValue(result)
            }
        }
        let identity = try await feature(device.identity)
        let names = try await feature(device.names)
        let battery = try await feature(device.battery)
        let hosts = try await feature(device.hosts)
        let firmware = try await feature(device.firmware)
        let onboard = try await feature(device.onboard)
        try DeviceError.checkCancellation()
        let attachment = connection.attachment
        let services = try DeviceError.require(attached[attachment.id], or: .closed)
        let unit = identity?.unit ?? device.pairingUnit.flatMap(featureValue) ?? nil
        let model = unit.flatMap { Device.Model(vendorID: $0.vendorID, productID: $0.modelIDs.first.map(UInt32.init)) }
        let serial = identity?.serial.flatMap(featureValue).flatMap { data in data.allSatisfy { $0 == 0 || $0 == .max } ? nil : Device.Identity.hardwareSerial(data) }
        let identifiers = Set([unit.map(Device.Identity.unit), serial].compactMap(\.self))
        let name = names.flatMap { featureValue($0.friendly) ?? featureValue($0.marketing) ?? featureValue($0.defaultName) } ?? slot?.name.flatMap(featureValue)
        let descriptor = connection.descriptor
        var row = slot == nil ? peripheral(connection, identities: descriptor.identities.union(identifiers)) : identify(identifiers, kind: names?.deviceKind ?? .other, name: name, model: model)
        row.record.kind = names?.deviceKind ?? row.kind
        row.record.title = name.flatMap { $0.isEmpty ? nil : $0 } ?? row.record.title
        row.record.model = model ?? row.model
        row.interfaces[attachment.id] = .init(
            registryID: attachment.registryID, connectionID: connection.id, descriptor: descriptor, usages: [:], serviceIDs: slot == nil ? services : [], position: slot?.position)
        row.hardware = .init(device: device, hosts: hosts, onboard: onboard)
        row.firmware = firmware?.compactMap(featureValue).first(where: \.active)?.display ?? row.firmware
        row.receive([battery.flatMap { Battery($0.status, receivedAt: $0.reading.receivedAt) }].compactMap(\.self), from: .hidpp)
        publish(row)
    }

    private func featureValue<Value>(_ result: Result<Value, DeviceError>) -> Value? {
        switch result {
        case .failure(.missingFeature), .failure(.unsupportedRoute): nil
        default: reading(result)
        }
    }

    // --- [COMMANDS]

    func release(_ id: Device.ID) async {
        await withTaskCancellationShield {
            await session?.input.release(id)
            await session?.motion.release(id)
        }
    }

    func releasingControls<Failure: Error>(for id: Device.ID, when releasing: Bool = true, during operation: () async throws(Failure) -> Void) async throws(Failure) {
        switch all[id: id]?.hidpp?.target {
        case let target? where releasing:
            update(id) { $0.hardware?.switching = true }
            defer {
                switch all[id: id]?.hardware {
                case let current? where current.device.target == target && current.switching: update(id) { $0.hardware?.switching = false }
                default: break
                }
            }
            await release(id)
            try await operation()
        default: try await operation()
        }
    }

    func selectHost(_ host: HIDPP.Host, for id: Device.ID) async throws(DeviceError) {
        let device = try DeviceError.require(all[id: id]?.hidpp, or: .staleTarget)
        try DeviceError.require(host.target == device.target, .staleTarget)
        try DeviceError.require(all[id: id]?.hosts?.current != host.index, .conflict)
        try await releasingControls(for: id) { () async throws(DeviceError) in
            try DeviceError.require(all[id: id]?.hardware?.device.target == device.target, .staleTarget)
            let submission = try await device.switchHost(to: host, until: .now + timing.request)
            do throws(DeviceError) {
                try await DeviceError.catching { try await Task.sleep(until: submission.completedAt + timing.confirmation, clock: .continuous) }
                let hosts = try await device.hosts(until: .now + timing.request)
                try DeviceError.require(all[id: id]?.hardware?.device.target == device.target, .staleTarget)
                update(id) { $0.hardware?.hosts = hosts }
                try DeviceError.require(hosts.current == host.index, .conflict)
            } catch .closed, .staleTarget { return }
        }
    }

    func setOnboard(_ mode: HIDPP.Onboard.Mode, for device: Device) async throws(DeviceError) { try await edit(mode, for: device, using: HIDPP.Device.setOnboardMode) { .success($0.mode) } }

    func selectProfile(_ index: UInt8, for device: Device) async throws(DeviceError) {
        try await edit(index, for: device, using: HIDPP.Device.selectProfile) { state in state.entries.map { _ in state.mode == .onboard && !state.isFactory ? state.index : nil } }
    }

    private func edit<Value: Equatable & Sendable>(
        _ setting: Value, for device: Device, using submit: (HIDPP.Device) -> (Value, HIDPP.Onboard, ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Onboard, Value>,
        reading: (HIDPP.Onboard) -> Result<Value?, DeviceError>
    ) async throws(DeviceError) {
        let id = device.id
        let prior = try DeviceError.require(device.onboard, or: .unsupportedRoute)
        let current = try DeviceError.require(all[id: id]?.hidpp, or: .staleTarget)
        let (readback, stopped): (Result<HIDPP.Onboard, DeviceError>, DeviceError?) =
            switch try await submit(current)(setting, prior, .now + timing.request) {
            case .unchanged(let value): (.success(value), nil)
            case .attempted(_, _, _, let error, let result): (result, error)
            }
        try DeviceError.require(all[id: id]?.hidpp?.target == current.target, .staleTarget)
        update(id) { $0.hardware?.onboard = try? readback.get() }
        let observed = try readback.flatMap(reading).mapError { $0.adding([stopped]) }.get()
        try DeviceError.require(stopped == nil && observed == setting, stopped ?? .conflict)
    }
}

nonisolated extension HIDPP.Onboard {
    var profileChoices: (selected: UInt8?, slots: [UInt8]) {
        let selected = mode == .onboard ? index : nil
        let slots = selectableProfiles
        return switch selected {
        case let current? where !slots.contains(current): (current, (slots + [current]).sorted())
        default: (selected, slots)
        }
    }
}

nonisolated extension HIDPP.Names {
    fileprivate var deviceKind: Device.Kind? {
        switch kind {
        case .keyboard, .numpad: .keyboard
        case .mouse, .trackball: .mouse
        case .trackpad: .trackpad
        case .headset: .headphones
        case .joystick, .gamepad, .steeringWheel, .programmableController: .controller
        case .speaker: .speaker
        default: nil
        }
    }
}

nonisolated extension HIDPP.Firmware { fileprivate var display: String? { if let major, let minor { "\(major).\(minor).\(build)" } else { nil } } }

extension Battery {
    fileprivate init?(_ status: HIDPP.Battery.Status, receivedAt: ContinuousClock.Instant) {
        let date = Date.now.addingTimeInterval(ContinuousClock.now.duration(to: receivedAt) / .seconds(1))
        switch status.percentage {
        case let level?: self.init(part: .single, source: .hidpp, date: date, level: Double(level), resolution: 1, charging: status.isCharging, lowWarningLevel: nil)
        case nil: return nil
        }
    }
}
