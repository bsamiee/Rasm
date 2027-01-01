private import AppKit
private import AsyncAlgorithms
private import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
internal import HIDDevices
private import Host
internal import IdentifiedCollections
private import Observation
internal import Tagged
private import WindowControl

private import struct os.OSAllocatedUnfairLock

// --- [DISCOVERY] -----------------------------------------------------------------------

extension Devices {
    func observeInput(_ access: Access) async {
        let wake = NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .didWake)
        let exits = Observations { access.otherApps.running(.options) }.removeDuplicates().dropFirst().filter { !$0 }.map { _ in () }
        let changes = Observations { access.monitorsInput }.removeDuplicates().map { _ in () }
        let metadata: [HIDUsage] = [.genericDesktop(.keyboard), .digitizers(.touchPad)]
        async let devices: Void = watch(HIDDiscovery(matching: metadata.map { .init(primaryUsage: $0) }), capture: false)
        await observeLatest(merge(wake, exits, changes)) { _ in
            let controls: [HIDUsage] = [.genericDesktop(.mouse), .genericDesktop(.gamepad), .genericDesktop(.joystick)]
            let capture = access.monitorsInput
            async let input: Void = self.watch(HIDDiscovery(matching: controls.map { .init(primaryUsage: $0) }), capture: capture)
            do { try await self.watch(HIDDiscovery(reportCollections: HIDPP.collections), capture: true) } catch { self.report(error) }
            await input
        }
        await devices
    }

    private func watch(_ discovery: HIDDiscovery, capture: Bool) async {
        let (notifications, sink) = AsyncStream.makeStream(of: HIDDiscovery.Change.self)
        let reader = Task {
            defer { sink.finish() }
            do { try await discovery.forEach { change in sink.yield(change) } } catch { report(error) }
        }
        var openings: [HIDDiscovery.Attachment.ID: Task<Void, Never>] = [:]
        await notifications.prefix { _ in !Task.isCancelled }.forEach { change in
            switch change {
            case .matched(let attachment) where attachment.registryID != self.session?.keyboard.virtualDeviceID:
                self.attached[attachment.id] = []
                openings[attachment.id] = Task {
                    async let refresh: Void = self.refreshServices(of: attachment, through: discovery)
                    await self.follow(attachment, through: discovery, capture: capture)
                    await refresh
                }
            case .matched: break
            case .removed(let attachment):
                self.attached[attachment.id] = nil
                let pending = openings.removeValue(forKey: attachment.id)
                pending?.cancel()
                self.withdraw(attachment.id)
                await pending?.value
            }
        }
        await withTaskCancellationShield {
            let devices = all.filter { row in row.interfaces.contains { key, interface in openings[key] != nil && interface.connectionID == row.hardware?.device.target.connectionID } }
            await devices.async.forEach { row in await release(row.id) }
            openings.values.forEach { $0.cancel() }
            await openings.values.async.forEach { pending in await pending.value }
            openings.keys.forEach { id in
                attached[id] = nil
                withdraw(id)
            }
        }
        reader.cancel()
        discovery.cancel()
        await reader.value
    }

    private func follow(_ attachment: HIDDiscovery.Attachment, through discovery: HIDDiscovery, capture: Bool) async {
        do throws(DeviceError) {
            do throws(DeviceError) { try await open(attachment, through: discovery, capture: capture) } catch .unsupportedReport where capture {
                try await open(attachment, through: discovery, capture: false)
            } catch .unanswered, .openFailed, .deadline, .inputLost, .busy, .staleTarget, .accessChanged {
                try await DeviceError.catching { try await Task.sleep(for: timing.services.delay) }
                try await open(attachment, through: discovery, capture: capture)
            }
        } catch { await close(error) }
    }

    private func refreshServices(of attachment: HIDDiscovery.Attachment, through discovery: HIDDiscovery) async {
        let schedule = timing.services
        let delays = [Duration.zero, schedule.delay] + schedule.retries
        do {
            try await delays.async.forEach { delay async throws(DeviceError) in
                try await DeviceError.catching { try await Task.sleep(for: delay) }
                try DeviceError.checkCancellation()
                let id = attachment.id
                let previous = try DeviceError.require(self.attached[id], or: .closed)
                let snapshot = Result { () throws(DeviceError) in try discovery.serviceIDs(for: attachment) }
                switch snapshot {
                case .failure(.inputLost): self.report(DeviceError.inputLost)
                case .failure(let error): throw error
                case .success(let services) where previous != services:
                    self.attached[id] = services
                    self.all.filter { $0.interfaces[id].map { $0.position == nil } == true }.forEach { row in self.update(row.id) { $0.interfaces[id]?.serviceIDs = services } }
                case .success: break
                }
            }
        } catch .closed { return } catch { report(error) }
    }

    private func open(_ attachment: HIDDiscovery.Attachment, through discovery: HIDDiscovery, capture: Bool) async throws(DeviceError) {
        let deadline = ContinuousClock.now + timing.request
        switch attachment.reference {
        case .device where !capture: try await discovery.withConnection(to: attachment, until: deadline) { connection async throws(DeviceError) in _ = try await self.attach(connection, usages: [:]) }
        case .reportCollection where !capture: throw .unsupportedReport
        case .device, .reportCollection:
            defer { withdraw(attachment.id) }
            let access = Self.observation(of: attachment, capacity: timing.capacity)
            try await discovery.withConnection(to: attachment, access: access, until: deadline) { connection, usages async throws(DeviceError) in
                do throws(DeviceError) {
                    let stream = try connection.events()
                    switch attachment.reference {
                    case .device:
                        let recipient = try await self.attach(connection, usages: usages)
                        try await stream.forEach { event async throws(DeviceError) in
                            try DeviceError.checkCancellation()
                            self.events.yield((recipient.withLock { $0 }, event))
                        }
                    case .reportCollection: try await self.listen(to: connection, stream: stream)
                    }
                } catch {
                    self.failures.yield((connection.id, error))
                    throw error
                }
            }
        }
    }

    private func close(_ error: DeviceError) async {
        switch error {
        case .closePending(let finish): do { try await withTaskCancellationShield { () async throws(DeviceError) in try await finish() } } catch { report(error) }
        case .aggregate(let errors): await withTaskCancellationShield { await errors.async.forEach { error in await close(error) } }
        case .excluded, .closed: break
        default: report(error)
        }
    }

    private nonisolated static func observation(of attachment: HIDDiscovery.Attachment, capacity: Int) -> HIDConnection.Access<[HIDConnection.Element.ID: HIDUsage]> {
        .observing { descriptor, elements throws(DeviceError) in
            try DeviceError.require(descriptor.isVirtual != true && descriptor.transport != .virtual, .excluded)
            switch attachment.reference {
            case .reportCollection: return (.init(capacity: capacity, reportIDs: [HIDReportID.allReports]), [:])
            case .device:
                let controller = descriptor.kind == .controller
                let axes: [HIDUsage] = [.genericDesktop(.x), .genericDesktop(.y), .genericDesktop(.wheel)]
                let motion = axes + [.consumer(.acPan)]
                let controls =
                    controller
                    ? axes + [.genericDesktop(.z), .genericDesktop(.rx), .genericDesktop(.ry), .genericDesktop(.rz), .genericDesktop(.slider), .genericDesktop(.dial), .genericDesktop(.hatSwitch)]
                    : motion
                let selected = elements.filter { $0.type == .input && controls.contains($0.usage) && (controller || $0.isRelative != false) }
                let reports = descriptor.fields.lazy.filter { $0.type == .input && $0.isVariable && $0.isRelative && !$0.isConstant }.filter { field in
                    (0..<min(field.usageCount, field.count)).contains { field.usage(at: $0).map(motion.contains) == true }
                }.compactMap(\.reportID)
                let ranges = controller ? [] : Set(reports).sorted().map { $0...$0 }
                let usages = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, $0.usage) })
                return (.init(capacity: capacity, reportIDs: ranges, elements: selected.map(\.id)), usages)
            }
        }
    }

    private func attach(_ connection: HIDConnection, usages: [HIDConnection.Element.ID: HIDUsage]) throws(DeviceError) -> OSAllocatedUnfairLock<Device.ID> {
        let descriptor = connection.descriptor
        let attachment = connection.attachment
        try DeviceError.require(descriptor.isVirtual != true && descriptor.transport != .virtual && attachment.registryID != session?.keyboard.virtualDeviceID, .excluded)
        let services = try DeviceError.require(attached[attachment.id], or: .closed)
        var row = peripheral(connection, identities: descriptor.identities)
        let recipient = OSAllocatedUnfairLock(initialState: row.id)
        row.interfaces[attachment.id] = .init(
            registryID: attachment.registryID, connectionID: connection.id, descriptor: descriptor, usages: usages, serviceIDs: services, position: nil, recipient: recipient)
        publish(row)
        return recipient
    }

    func peripheral(_ connection: HIDConnection, identities: Set<Device.Identity>) -> Device {
        let descriptor = connection.descriptor
        return identify(identities, kind: descriptor.kind, name: descriptor.product, model: descriptor.model, builtIn: descriptor.isBuiltIn == true, registryID: connection.attachment.registryID)
    }

    func withdraw(_ attachment: HIDDiscovery.Attachment.ID, position: UInt8? = nil) {
        let owners = all.compactMap { device in device.interfaces[attachment].flatMap { position == nil || position == $0.position ? device.id : nil } }
        owners.forEach { id in
            update(id) { row in
                let link = row.interfaces.removeValue(forKey: attachment)
                switch row.hardware?.device.target {
                case let target? where target.connectionID == link?.connectionID:
                    row.hardware = nil
                    row.receive([], from: .hidpp)
                default: break
                }
            }
        }
    }
}

// --- [IDENTITY] ------------------------------------------------------------------------

nonisolated extension HIDConnection.Descriptor {
    var kind: Device.Kind {
        switch primaryUsage {
        case .digitizers(.touchPad): .trackpad
        case .genericDesktop(.keyboard): .keyboard
        case .genericDesktop(.mouse): .mouse
        case .genericDesktop(.gamepad), .genericDesktop(.joystick): .controller
        default: .other
        }
    }

    var model: Device.Model? { .init(vendorID: vendorID, productID: productID) }

    var identities: Set<Device.Identity> {
        let identifiers = [physicalDeviceUniqueID, uniqueID, serialNumber].compactMap { $0 }.filter { !$0.isEmpty }
        let addresses: [Device.Identity] =
            switch transport {
            case .bluetooth, .bluetoothLowEnergy, .bluetoothAACP: identifiers.compactMap(Device.Identity.address(of:))
            default: []
            }
        let durable: [Device.Identity?] = [
            physicalDeviceUniqueID.flatMap { $0.isEmpty ? nil : .physical($0) }, uniqueID.flatMap { $0.isEmpty ? nil : .unique($0) }, .serial(serialNumber, vendor: vendorID)
        ]
        return isBuiltIn == true && kind != .other ? [.builtIn(kind)] : Set(durable.compactMap(\.self) + addresses)
    }
}
