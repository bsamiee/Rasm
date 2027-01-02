private import AsyncAlgorithms
private import CasePathsCore
private import Concurrency
public import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothPeripheral {
    public struct ScanOptions: Sendable {
        public let lifetime: Duration
        public let minimumSignal: Int8
        public let switchingMargin: UInt8

        public init(lifetime: Duration = .seconds(30), minimumSignal: Int = -80, switchingMargin: Int = 10) {
            self.lifetime = max(.zero, lifetime)
            self.minimumSignal = Int8(clamping: minimumSignal)
            self.switchingMargin = UInt8(clamping: switchingMargin)
        }

        fileprivate func threshold(replacing previous: Int?) -> Int { max(Int(minimumSignal), previous.map { $0 + Int(switchingMargin) } ?? Int.min) }
    }

    public enum Discovery: Hashable, Sendable {
        case discovered(Advertisement, pairing: BluetoothDevice?)
        case lost(Advertisement)
    }

    public enum Connection: Hashable, Sendable {
        case connected(BluetoothPeripheral)
        case disconnected(UUID)
    }

    struct Connections: Sendable {
        private var devices: [UUID: (connected: Bool, failure: HostError?)] = [:]

        mutating func receive(_ result: Result<[Battery], HostError>, from peripheral: BluetoothPeripheral) -> [Result<Connection, HostError>] {
            let id = peripheral.id
            switch result {
            case .success(let services):
                devices[id] = (true, nil)
                return [.success(.connected(peripheral.holding(services)))]
            case .failure(.absent(.bluetoothPeripheral(id))): return remove(id)
            case .failure(let error) where devices[id]?.failure == error: return []
            case .failure(let error):
                let offline = error.is(\.bluetoothUnavailable)
                let disconnected = offline ? remove(id) : []
                devices[id] = (devices[id]?.connected == true, error)
                return disconnected + [.failure(error)]
            }
        }

        mutating func remove(_ id: UUID) -> [Result<Connection, HostError>] { devices.removeValue(forKey: id)?.connected == true ? [.success(.disconnected(id))] : [] }
    }

    struct Scan: Sendable {
        enum Event: Sendable {
            case paired([BluetoothDevice])
            case advertised(Advertisement)
            case elapsed
            case failed(HostError)
            case unavailable(HostError)
            case ended
        }

        private let options: ScanOptions
        private var pairings: [BluetoothDevice.Address: BluetoothDevice] = [:]
        private var advertisements: [UUID: (sample: Advertisement, expiry: ContinuousClock.Instant)] = [:]

        init(_ options: ScanOptions) { self.options = options }

        var expiry: ContinuousClock.Instant? { advertisements.values.lazy.map(\.expiry).min() }

        mutating func receive(_ event: Event, at now: ContinuousClock.Instant) -> [Result<Discovery, HostError>] {
            let expired = advertisements.values.filter { $0.expiry <= now }.map(\.sample)
            let departures = expired.map { sample in
                advertisements[sample.peripheral.id] = nil
                return Result<Discovery, HostError>.success(.lost(sample))
            }
            switch event {
            case .elapsed, .ended: return departures
            case .failed(let error): return departures + exchange(&advertisements, with: [:]).values.map { .success(.lost($0.sample)) } + [.failure(error)]
            case .unavailable(let error): return departures + reconcile([]) + [.failure(error)]
            case .paired(let devices): return departures + reconcile(devices)
            case .advertised(let sample): return departures + discover(sample, at: now).map(Result.success)
            }
        }

        private mutating func reconcile(_ devices: [BluetoothDevice]) -> [Result<Discovery, HostError>] {
            let grouped = Dictionary(grouping: devices, by: \.address)
            let unique = grouped.values.compactMap { devices -> (BluetoothDevice.Address, BluetoothDevice)? in
                devices.count == 1 ? devices.first.flatMap { device in device.address.map { ($0, device) } } : nil
            }
            let previous = exchange(&pairings, with: Dictionary(uniqueKeysWithValues: unique))
            return advertisements.values.compactMap { sample, _ in
                sample.peripheral.address.flatMap { address in previous[address] == pairings[address] ? nil : .success(.discovered(sample, pairing: pairings[address])) }
            }
        }

        private mutating func discover(_ sample: Advertisement, at now: ContinuousClock.Instant) -> [Discovery] {
            let peripheral = sample.peripheral
            let address = peripheral.address
            let previous = address.flatMap { address in advertisements.values.first { $0.sample.peripheral.address == address }?.sample }
            let replacing = previous?.peripheral.id == peripheral.id ? nil : previous
            switch sample.rssi {
            case let signal? where signal >= options.threshold(replacing: replacing?.rssi):
                let replaced = replacing.map { $0.peripheral.id } ?? peripheral.id
                let prior = advertisements.removeValue(forKey: replaced)?.sample
                let displaced = advertisements.updateValue((sample, now + options.lifetime), forKey: peripheral.id)?.sample
                let lost = [prior, displaced].compactMap(\.self).filter { $0.peripheral.address != address }.map(Discovery.lost)
                return prior?.describes(sample) == true ? [] : lost + [.discovered(sample, pairing: address.flatMap { pairings[$0] })]
            default: return []
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BluetoothPeripheral.Advertisement {
    fileprivate func describes(_ other: Self) -> Bool {
        peripheral == other.peripheral && localName == other.localName && proximity == other.proximity && isConnectable == other.isConnectable && serviceData[.battery] == other.serviceData[.battery]
    }
}

extension BluetoothPeripheral {
    public static func connectionChanges(
        refreshingOn signals: some AsyncSequence<Void, Never> & Sendable, within limit: Duration
    ) -> some AsyncSequence<Result<Connection, HostError>, Never> & Sendable {
        PerIterator {
            ThrowingStream<Result<Connection, HostError>, Never> { output in
                let connections = Mutex(Connections())
                let inventories = signals.compactReadings(
                    { () -> [UUID: BluetoothPeripheral]? in
                        do throws(HostError) {
                            let peripherals = try await connectedPeripherals(until: .now + limit)
                            return Dictionary(uniqueKeysWithValues: peripherals.map { ($0.id, $0) })
                        } catch .cancelled { return nil } catch {
                            output.yield(.failure(error))
                            return error.is(\.bluetoothUnavailable) ? [:] : nil
                        }
                    }, removingDuplicates: { _, _ in false })
                await inventories.forEachKeyed(removed: { id in connections.withLock { $0.remove(id) }.forEach { output.yield($0) } }) { _, peripheral in
                    await peripheral.batteryChanges(until: .now + limit).prefix { _ in !Task.isCancelled }.forEach { result in
                        connections.withLock { $0.receive(result, from: peripheral) }.forEach { output.yield($0) }
                    }
                }
            }
        }
    }

    public static func discoveries(_ options: ScanOptions) -> some AsyncSequence<Result<Discovery, HostError>, Never> & Sendable {
        PerIterator {
            ThrowingStream<Result<Discovery, HostError>, Never> { output in
                let (deadlines, schedule) = AsyncStream<ContinuousClock.Instant?>.makeStream(bufferingPolicy: .bufferingNewest(1))
                defer { schedule.finish() }
                let elapsed = deadlines.removeDuplicates().compacted().compactMap { deadline -> Scan.Event? in
                    do {
                        try await Task.sleep(until: deadline, clock: .continuous)
                        return .elapsed
                    } catch is CancellationError { return nil } catch { return .failed(.foundation(.bluetooth, error as NSError)) }
                }
                let paired = BluetoothDevice.linkChanges().map { result -> Scan.Event in
                    switch result {
                    case .success(let devices): .paired(devices)
                    case .failure(let error): .unavailable(error)
                    }
                }
                let advertised = advertisements(batteriesOnly: true, allowDuplicates: true).map { result -> Scan.Event in
                    switch result {
                    case .success(let sample): .advertised(sample)
                    case .failure(let error): .failed(error)
                    }
                }
                var scan = Scan(options)
                let events = merge(chain(advertised, CollectionOfOne(Scan.Event.ended).async), paired, elapsed)
                await events.prefix { event in
                    switch event {
                    case .ended: false
                    default: !Task.isCancelled
                    }
                }.forEach { event in
                    scan.receive(event, at: .now).forEach { output.yield($0) }
                    schedule.yield(scan.expiry)
                }
            }
        }
    }
}
