private import Algorithms
private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import Foundation
private import Host
private import IdentifiedCollections
private import Observation
private import Tagged

// --- [BATTERY SERVICE] -----------------------------------------------------------------

extension Devices {
    func observeBatteries(on discovery: AsyncStream<Void>) async {
        let links = Observations { [self] in Set(all.compactMap { row in row.pairing?.isConnected == true || !row.interfaces.isEmpty ? row.id : nil }) }.removeDuplicates().map { _ in () }
        let timeout = timing.request
        let inventory = merge(links, discovery, refreshes()).compactMap { [self] _ in
            let result = await Result { () async throws(HostError) in try await BluetoothPeripheral.connectedBatteries(until: .now + timeout) }
            return await reading(result)?.keyed(by: \.id)
        }
        await observe(inventory, removed: disconnect) { _, peripheral in
            await peripheral.batteryChanges(until: .now + self.timing.request).prefix { _ in !Task.isCancelled }.forEach { result in
                switch result {
                case .failure(let error):
                    self.disconnect(peripheral.id)
                    self.report(error)
                case .success(let samples):
                    var row = self.identify([.peripheral(peripheral.id)], kind: .other, name: peripheral.name)
                    row.gatt = peripheral.id
                    row.receive(self.batteries(samples), from: .gatt)
                    self.publish(row)
                }
            }
        }
    }

    private func batteries(_ samples: [BluetoothPeripheral.Battery]) -> [Battery] {
        func failure<Value>(_ result: Result<Value, HostError>?) -> HostError? {
            switch result {
            case .failure(let error): error
            default: nil
            }
        }
        let issues = samples.flatMap { [failure($0.presentation), failure($0.notifications), failure($0.statusNotifications)] }
        Set(issues.compactMap(\.self)).forEach(report)
        let readings = samples.compactMap { sample -> Battery? in
            let power = sample.status.flatMap(reading)
            let part = Battery.Part(position: sample.position ?? power?.position, sole: samples.count == 1)
            let level = reading(sample.percentage)
            let value = power.flatMap { source in source.percentage.map { ($0, source.observedAt) } }
            let latest = value.flatMap { $0.1 >= sample.observedAt || level == nil ? $0 : nil } ?? level.map { ($0, sample.observedAt) }
            return switch (part, latest) {
            case (let part?, (let percent, let date)?) where power?.isPresent != false:
                Battery(part: part, source: .gatt, date: date, level: Double(percent), resolution: 1, charging: power?.isCharging, lowWarningLevel: nil)
            default: nil
            }
        }
        return Dictionary(grouping: readings, by: \.part).values.compactMap { $0.count == 1 ? $0.first : nil }
    }

    private func disconnect(_ id: UUID) {
        switch all.first(where: { $0.gatt == id }) {
        case let row?:
            update(row.id) { device in
                device.gatt = nil
                device.receive([], from: .gatt)
            }
        case nil: break
        }
    }

    // --- [CASE AND EARPIECES]

    func observeProximity(notifying discovery: AsyncStream<Void>.Continuation) async {
        let activity = AsyncStream<BluetoothPeripheral.Advertisement>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let expiry: Void = activity.stream.debounce(for: timing.proximityLifetime).forEach { sample in await self.departed(sample) }
        var advertised: [UUID: ContinuousClock.Instant] = [:]
        await BluetoothPeripheral.advertisements().prefix { _ in !Task.isCancelled }.forEach { result in
            switch self.reading(result) {
            case nil:
                advertised.removeAll()
                self.departed(self.nearby)
            case let sample?:
                let id = sample.peripheral.id
                let now = ContinuousClock.now
                switch sample.batteryStatus {
                case let result?: self.receive(result, from: id)
                case nil: break
                }
                switch advertised[id] {
                case let expiry? where expiry > now: break
                case _ where sample.advertises(.battery):
                    advertised = advertised.filter { $0.value > now }
                    advertised[id] = now + self.timing.proximityLifetime
                    discovery.yield()
                default: break
                }
                let previous = self.nearby
                let competing = previous?.peripheral.id != id
                let threshold = competing ? previous?.rssi.map { $0 + self.timing.switchingMargin } : nil
                switch (sample.proximity, sample.rssi) {
                case (let proximity?, let signal?) where signal >= max(self.timing.minimumSignal, threshold ?? self.timing.minimumSignal):
                    self.nearby = sample
                    activity.continuation.yield(sample)
                    switch previous {
                    case let last? where !competing && last.proximity == proximity: break
                    default: self.arrived(sample, proximity: proximity, replacing: competing ? previous : nil)
                    }
                default: break
                }
            }
        }
        activity.continuation.finish()
        discovery.finish()
        departed(nearby)
        await expiry
    }

    private func receive(_ result: Result<BluetoothPeripheral.Battery.Status, HostError>, from id: UUID) {
        switch all.first(where: { $0.gatt == id }) {
        case let row?:
            let status = reading(result)
            var values = row.live[.gatt] ?? [:]
            let part = Battery.Part(position: status?.position, sole: values.isEmpty || values[.single] != nil)
            switch (part, status) {
            case (let part?, let status?) where (values[part]?.date ?? .distantPast) < status.observedAt && (status.percentage != nil || (!status.isPresent && values[part] != nil)):
                values[part] = status.percentage.map { level in
                    Battery(part: part, source: .gatt, date: status.observedAt, level: Double(level), resolution: 1, charging: status.isCharging, lowWarningLevel: nil)
                }
                update(row.id) { $0.receive(Array(values.values), from: .gatt) }
            default: break
            }
        case nil: break
        }
    }

    private func arrived(_ sample: BluetoothPeripheral.Advertisement, proximity: BluetoothPeripheral.Proximity, replacing other: BluetoothPeripheral.Advertisement?) {
        departed(other)
        let id = sample.peripheral.id
        let known = all.first { $0.advertisement?.peripheral.id == id || $0.record.identities.contains(.peripheral(id)) }
        var row = known ?? identify([], kind: .headphones, name: sample.peripheral.name ?? proximity.localizedModelName ?? sample.localName)
        row.advertisement = sample
        row.record.kind = .headphones
        row.isLidClosed = proximity.isLidClosed ?? row.isLidClosed
        row.receive(proximity.samples(at: sample.observedAt), from: .proximity)
        publish(row)
    }

    private func departed(_ sample: BluetoothPeripheral.Advertisement?) {
        switch sample {
        case let sample? where nearby == sample || nearby?.peripheral.id != sample.peripheral.id:
            nearby = nearby == sample ? nil : nearby
            switch all.first(where: { $0.advertisement?.peripheral.id == sample.peripheral.id }) {
            case let row?:
                update(row.id) { device in
                    device.record.lastSeen = max(device.lastSeen ?? .distantPast, sample.observedAt)
                    device.advertisement = nil
                    device.isLidClosed = nil
                    device.receive([], from: .proximity)
                }
            case nil: break
            }
        default: break
        }
    }
}

nonisolated extension Battery.Part {
    fileprivate init?(position: OpenEnum<BluetoothPeripheral.Battery.Position>?, sole: Bool) {
        switch position {
        case .known(.left): self = .left
        case .known(.right): self = .right
        case .known(.main), .known(.internalBattery): self = .single
        case _ where sole: self = .single
        default: return nil
        }
    }
}

nonisolated extension BluetoothPeripheral.Proximity {
    fileprivate func samples(at date: Date) -> [Battery] {
        [(Battery.Part.right, right), (.left, left), (.enclosure, enclosure)].compactMap { part, value in
            value.map { Battery(part: part, source: .proximity, date: date, level: Double($0.percentage), resolution: Double(Level.resolution), charging: $0.isCharging, lowWarningLevel: nil) }
        }
    }
}
