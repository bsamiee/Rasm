private import AsyncAlgorithms
private import Concurrency
internal import CoreHID
private import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
private import IdentifiedCollections
private import Observation
private import Pointer
private import Privacy
private import PrivacyUI
internal import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Devices {

    static let categories: [DeviceModel.Category] = [.trackpad, .mouse, .controller, .keyboard]

    // --- [DISCOVERY]

    func observeInput(_ access: Access) async {
        let isListening = Observations { access.permissions[.listenEvent]?.allowsUse == true }.removeDuplicates()
        let metadata: [HIDUsage] = [.genericDesktop(.keyboard), .digitizers(.touchPad)]
        async let devices: Void = watch(HIDDiscovery(matching: metadata.map { .init(primaryUsage: $0) }), capture: false)
        await combineLatest(chain([()].async, wakes), isListening).forEachLatest { @MainActor [self] _, monitorsInput in
            let controls: [HIDUsage] = [.genericDesktop(.mouse), .genericDesktop(.gamepad), .genericDesktop(.joystick), .genericDesktop(.multiAxisController)]
            async let input: Void = watch(HIDDiscovery(matching: controls.map { .init(primaryUsage: $0) }), capture: monitorsInput)
            do throws(DeviceError) { try await watch(HIDDiscovery(reportCollections: HIDPP.collections), capture: true, includingProtected: monitorsInput) } catch { session?.report(error) }
            await input
        }
        await devices
    }

    private func watch(_ discovery: HIDDiscovery, capture: Bool, includingProtected: Bool = true) async {
        let capacity = timing.capacity
        let options = HIDDiscovery.SessionOptions(refresh: timing.services, request: timing.request, includesProtected: includingProtected)
        do throws(DeviceError) {
            try await discovery.withConnections(
                access: { _ in capture ? Self.observation(capacity: capacity) : nil }, options: options, onFailure: { @MainActor [self] _, error in session?.report(error) },
                beforeClosing: { @MainActor [self] session in await releaseDevices(on: session.connection) },
                { @MainActor [self] session async throws(DeviceError) in
                    let id = session.attachment.id
                    (attached[id], decoders[session.connection.id]) = (session.serviceIDs, session.prepared)
                    defer {
                        (attached[id], decoders[session.connection.id]) = (nil, nil)
                        withdraw(id)
                    }
                    async let _: Void = followServices(of: session)
                    do throws(DeviceError) { try await follow(session) } catch {
                        failures.yield((session.connection.id, error))
                        throw error
                    }
                })
        } catch { self.session?.report(error) }
    }

    private nonisolated static func observation(capacity: Int) -> HIDConnection.Access<MotionDecoder> {
        .observing { descriptor, elements throws(DeviceError) in
            try DeviceError.require(descriptor.isVirtual != true && descriptor.transport != .virtual, .excluded)
            let isController = descriptor.categories.contains(.controller)
            let decoder = try MotionDecoder(descriptor, elements: elements, axes: isController ? MotionDecoder.controller : MotionDecoder.pointing, includesAbsolute: isController)
            return (decoder.selection(capacity: capacity), decoder)
        }
    }

    private func follow(_ session: HIDDiscovery.Session<MotionDecoder>) async throws(DeviceError) {
        let connection = session.connection
        switch (session.attachment.reference, session.prepared) {
        case (.reportCollection, nil): throw .unsupportedReport
        case (.reportCollection, .some): try await listen(to: connection)
        case (.device, let decoder?):
            let stream = try connection.events()
            let recipient = try attach(connection, usages: decoder.elements)
            try await forward(stream, to: recipient, decoding: connection.descriptor.categories.contains(.controller) ? decoder : nil, from: session.attachment.registryID)
        case (.device, _):
            _ = try attach(connection, usages: [:])
            try await DeviceError.catching { try await Task.waitForCancellation() }
        }
    }

    @concurrent private nonisolated func forward(
        _ stream: some AsyncSequence<HIDConnection.Event, DeviceError> & Sendable, to recipient: DeviceInventory<Device.ID>.Interface, decoding axes: MotionDecoder?, from instance: UInt64
    ) async throws(DeviceError) {
        var decoder = axes
        try await stream.forEach { event async throws(DeviceError) in
            try DeviceError.checkCancellation()
            let id = recipient.owner
            events.yield((id, event))
            try decoder?.decode(event.input).forEach { sample in self.axes.yield((id, instance, sample)) }
        }
    }

    private func followServices(of session: HIDDiscovery.Session<MotionDecoder>) async {
        let id = session.attachment.id
        do throws(DeviceError) {
            try await session.services.forEach { services in
                attached[id] = services
                update(where: { $0.interfaces[id] != nil }) { $0.entry.setServices(services, for: id) }
            }
        } catch .closed { return } catch { self.session?.report(error) }
    }

    private func releaseDevices(on connection: HIDConnection) async {
        let rows = all.filter { row in row.hardware?.device.target.connectionID == connection.id }
        await rows.async.forEach { row in await release(row.id) }
    }

    // --- [INVENTORY]

    private func attach(_ connection: HIDConnection, usages: [HIDConnection.Element.ID: HIDUsage]) throws(DeviceError) -> DeviceInventory<Device.ID>.Interface {
        let (descriptor, attachment) = (connection.descriptor, connection.attachment)
        try DeviceError.require(descriptor.isVirtual != true && descriptor.transport != .virtual && attachment.registryID != session?.keyboard.virtualDeviceID, .excluded)
        let entry = receive(.init(connection, usages: usages, services: attached[attachment.id] ?? [], categories: Self.categories))
        return try DeviceError.require(entry.interfaces[attachment.id], or: .staleTarget)
    }

    func withdraw(_ attachment: HIDDiscovery.Attachment.ID, position: UInt8? = nil) {
        update(where: { $0.interfaces[attachment].map { position == nil || position == $0.position } == true }, { inventory.withdraw(attachment, from: &$0.entry) })
    }
}
