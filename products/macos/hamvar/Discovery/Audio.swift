private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import Files
private import HIDDevices
internal import Host
private import IdentifiedCollections
private import Observation
internal import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Devices {

    // --- [ROUTES]

    func observeAudio(_ session: Session) async {
        async let inputs: Void = follow(.input) { [self] device in input = device }
        async let outputs: Void = follow(.output) { [self] device in output = device }
        async let keptInput: Void = keep(.input, in: session) { $0.input }
        async let keptOutput: Void = keep(.output, in: session) { $0.output }
        async let listening: Void = listen()
        defer { (audio, input, output) = ([], nil, nil) }
        await AudioDevice.changes().prefix { _ in !Task.isCancelled }.forEach { inventory in audio = reading(inventory) ?? [] }
        _ = await (inputs, outputs, keptInput, keptOutput, listening)
    }

    private func follow(_ route: AudioDevice.Route, _ receive: @escaping @MainActor (AudioDevice?) -> Void) async {
        await route.changes().prefix { _ in !Task.isCancelled }.forEach { device in receive(reading(device) ?? nil) }
    }

    private func keep(_ route: AudioDevice.Route, in session: Session, by rule: @escaping @MainActor (AudioSettings) -> AudioSettings.Route) async {
        await Observations { rule(session.store.audio) }.removeDuplicates().forEachLatest { @MainActor [self] rule in
            await route.keep(rule.destinations, within: timing.connection) { @MainActor [self] result in
                switch result {
                case .success(let device): session.indicators.present(.route(device.name))
                case .failure(let error): session.report(error)
                }
            }
        }
    }

    fileprivate func connectedOutput(for id: Device.ID, on link: BluetoothDevice) async throws(HostError) -> AudioDevice {
        let endpoints = Observations { [self] () -> Result<AudioDevice, HostError>? in
            let row = all[id: id]
            let isLinked = row?.pairing?.id == link.id && row?.pairing?.isConnected == true
            return isLinked ? row?.endpoint.map(Result.success) : .failure(.superseded(.bluetoothDevice(link.id)))
        }
        return try HostError.require(await endpoints.compactMap(\.self).first { _ in true }, or: .cancelled).get()
    }

    // --- [LISTENING]

    private func listen() async {
        let links = Observations { [self] in Dictionary(uniqueKeysWithValues: all.compactMap { row in row.entry.audioLink.map { (row.id, $0) } }) }
        await links.removeDuplicates().forEachKeyed { @MainActor [self] id, link in await listen(id, to: link) }
    }

    private func listen(_ id: Device.ID, to pairing: BluetoothDevice) async {
        defer { update(where: { $0.id == id && $0.pairing == pairing }, { $0.entry.output = nil }) }
        await pairing.audioChanges(for: .output).prefix { _ in !Task.isCancelled }.forEach { result in
            let accessory = reading(result) ?? nil
            accessory?.issues.forEach { session?.report($0) }
            update(where: { $0.id == id && $0.pairing == pairing }) { $0.entry.output = accessory }
        }
    }

    func setListeningMode(_ mode: AudioDevice.ListeningMode, for id: Device.ID) async throws(HostError) {
        let endpoint = try HostError.require(all[id: id]?.endpoint, or: .absent(.audioDevices))
        _ = try await endpoint.setListeningMode(mode, confirmingFor: timing.confirmation, until: .now + timing.request)
    }
}

nonisolated extension AudioSettings.Route { fileprivate var destinations: [AudioDevice.ID] { [preferred, fallback].compactMap(\.self) } }

extension BluetoothDevice {
    @MainActor func routeOutput(for id: Device.ID, in devices: Devices, until deadline: ContinuousClock.Instant) async throws(HostError) {
        let endpoint = try await Task.withDeadline(at: deadline, clock: ContinuousClock(), or: .timedOut(.audioRoute(.output))) { () async throws(HostError) -> AudioDevice in
            try await devices.connectedOutput(for: id, on: self)
        }
        _ = try await AudioDevice.Route.output.select(endpoint, respecting: devices.session?.store.audio.output.destinations ?? [], until: deadline)
    }
}
