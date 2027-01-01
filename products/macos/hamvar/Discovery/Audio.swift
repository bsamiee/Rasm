private import AsyncAlgorithms
private import Concurrency
private import Encoding
internal import Host
private import IdentifiedCollections
private import Observation
internal import Tagged

// --- [ROUTING] -------------------------------------------------------------------------

extension Devices {
    func observeAudio(_ session: Session) async {
        async let inputs: Void = follow(.input, in: session)
        async let outputs: Void = follow(.output, in: session)
        let pairings = Observations { [self] in Dictionary(uniqueKeysWithValues: all.compactMap { row in row.pairing.flatMap { link in row.kind.isAudio && link.isConnected ? (row.id, link) : nil } })
        }.removeDuplicates()
        async let endpoints: Void = observe(pairings, during: listen)
        defer {
            audio = []
            input = nil
            output = nil
        }
        await AudioDevice.changes().forEach { inventory in self.audio = self.reading(inventory) ?? [] }
        _ = await (inputs, outputs, endpoints)
    }

    private func follow(_ route: AudioDevice.Route, in session: Session) async {
        let destinations = Observations { [self] in
            let settings = session.store.preferences.audio
            let rule = route == .input ? settings.input : settings.output
            return rule.destination(in: audio, for: route)
        }.removeDuplicates()
        await observeLatest(destinations) { destination in
            await route.changes().prefix { _ in !Task.isCancelled }.forEach { result in
                let current = self.reading(result) ?? nil
                switch route {
                case .input: self.input = current
                case .output: self.output = current
                case .soundEffects: return
                }
                switch (destination, result) {
                case (let uid?, .success) where uid != current?.uid:
                    do throws(HostError) {
                        let deadline = ContinuousClock.now + self.timing.connection
                        let chosen = try await route == .output ? self.selectOutput(uid, until: deadline) : route.select(uid: uid, until: deadline)
                        try HostError.checkCancellation()
                        session.indicators.keptRoute(chosen.name)
                    } catch { self.report(error) }
                default: break
                }
            }
        }
    }

    private func selectOutput(_ uid: String, until deadline: ContinuousClock.Instant) async throws(HostError) -> AudioDevice {
        try await selections.value(for: uid) { () async throws(HostError) in try await AudioDevice.Route.output.select(uid: uid, until: deadline) }
    }

    func routeOutput(to link: BluetoothDevice, for id: Device.ID, until deadline: ContinuousClock.Instant) async throws(HostError) {
        let endpoint = try await Task.withDeadline(at: deadline, clock: ContinuousClock(), or: .timedOut(.audioRoute(.output))) { [self] () async throws(HostError) -> AudioDevice in
            try await connectedOutput(for: id, on: link)
        }
        let locked = session?.store.preferences.audio.output.destination(in: audio, for: .output)
        try HostError.require(locked == nil || locked == endpoint.uid, .superseded(.audioRoute(.output)))
        try HostError.require(all[id: id]?.endpoint == endpoint, .superseded(.bluetoothDevice(link.id)))
        let selected = try await selectOutput(endpoint.uid, until: deadline)
        try HostError.require(selected.objectID == endpoint.objectID && all[id: id]?.endpoint == endpoint, .superseded(.audioRoute(.output)))
    }

    private func connectedOutput(for id: Device.ID, on link: BluetoothDevice) async throws(HostError) -> AudioDevice {
        var iterator = Observations { [self] in all[id: id] }.makeAsyncIterator()
        while let row = await iterator.next(isolation: #isolation) {
            try HostError.checkCancellation()
            try HostError.require(row?.pairing?.id == link.id && row?.pairing?.isConnected == true, .superseded(.bluetoothDevice(link.id)))
            switch row?.endpoint {
            case let endpoint?: return endpoint
            case nil: continue
            }
        }
        throw .cancelled
    }

    // --- [LISTENING]

    private func listen(_ id: Device.ID, to pairing: BluetoothDevice) async {
        let available = Observations { [self] in audio }.removeDuplicates()
        let endpoints = available.map { [self] devices -> AudioDevice? in
            let result = await Result { () async throws(HostError) in try await pairing.audioDevice(for: .output) }
            let resolved = await reading(result) ?? nil
            return resolved.flatMap { devices.contains($0) ? $0 : nil }
        }.removeDuplicates()
        await observeLatest(endpoints) { endpoint in
            switch endpoint {
            case let device? where self.all[id: id]?.pairing == pairing && self.audio.contains(device):
                self.update(id) { $0.output = .init(endpoint: device) }
                defer {
                    switch self.all[id: id]?.endpoint {
                    case let current? where current == device: self.update(id) { $0.output = nil }
                    default: break
                    }
                }
                let changes = combineLatest(device.listeningChanges(), device.earPlacementChanges())
                await changes.prefix { _ in !Task.isCancelled }.forEach { mode, placement in
                    let listening = self.reading(mode) ?? nil
                    let worn = (self.reading(placement) ?? nil)?.status.flatMap(self.reading)
                    self.update(id) { row in
                        row.output?.listening = listening
                        row.output?.placement = worn
                    }
                }
            default: break
            }
        }
    }

    func setListeningMode(_ mode: AudioDevice.ListeningMode, for id: Device.ID) async throws(HostError) {
        let endpoint = try HostError.require(all[id: id]?.endpoint, or: .absent(.audioDevices))
        _ = try await endpoint.setListeningMode(mode, confirmingFor: timing.confirmation, until: .now + timing.request)
        try HostError.require(all[id: id]?.endpoint == endpoint, .superseded(.audioRoute(.output)))
    }
}

nonisolated extension AudioSettings.Route {
    fileprivate func destination(in devices: [AudioDevice], for route: AudioDevice.Route) -> String? {
        func eligible(_ uid: String) -> Bool { devices.contains { $0.uid == uid && $0.canBeDefault(for: route) == .success(true) } }
        return preferred.flatMap { preferred in eligible(preferred) ? preferred : fallback.flatMap { eligible($0) ? $0 : nil } }
    }
}
