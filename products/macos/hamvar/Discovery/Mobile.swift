private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import Foundation
private import Host
private import IdentifiedCollections
private import Network
private import Observation
private import Privacy
private import Tagged

// --- [MOBILE DEVICES] ------------------------------------------------------------------

extension Devices {
    private nonisolated enum Route: Equatable, Sendable {
        case attached(MobileDevice)
        case companion(MobileDevice, via: MobileDevice)

        var link: MobileDevice {
            switch self {
            case .attached(let device), .companion(let device, _): device
            }
        }

        static func inventory(_ devices: [MobileDevice], granted: Bool) -> [String: [Self]] {
            let local = devices.filter { $0.interface == .usb || $0.interface == .direct }
            let available = local + devices.filter { granted && $0.interface == .network }
            let paired = devices.filter { $0.interface == .companion }.flatMap { watch in
                available.compactMap { phone -> Self? in
                    let phoneID = watch.pairedCompanionUDID
                    let watchID = phone.pairedWatchUDID
                    let matches = (phoneID ?? phone.udid) == phone.udid && (watchID ?? watch.udid) == watch.udid
                    return matches && (phoneID != nil || watchID != nil) ? .companion(watch, via: phone) : nil
                }
            }
            return Dictionary(grouping: available.map(Self.attached) + paired, by: \.link.udid)
        }

        func read(until deadline: ContinuousClock.Instant) async throws(HostError) -> (MobileDevice, Result<MobileDevice.Battery, HostError>) {
            @Sendable func sample() async throws(HostError) -> (MobileDevice, Result<MobileDevice.Battery, HostError>) {
                let device = link.deviceClass == nil ? try await link.identified(until: deadline) : link
                let battery = await Result { () async throws(HostError) in try await device.battery(until: deadline) }
                try HostError.checkCancellation()
                return (device, battery)
            }
            return switch self {
            case .attached: try await sample()
            case .companion(let watch, let phone):
                try await phone.withHeartbeat(until: deadline) { () async throws(HostError) in
                    let identifiers = try await phone.companionIdentifiers(until: deadline)
                    try HostError.require(identifiers.contains(watch.udid), .absent(.mobileDevice(watch.id)))
                    return try await sample()
                }
            }
        }
    }

    func observeMobile(_ access: Access) async {
        async let requests: Void = observeNetworkRequests(access)
        let snapshots = MobileDevice.changes().compactMap { [self] result in await reading(result) }
        let attachments = chain(snapshots, CollectionOfOne([MobileDevice]()).async).removeDuplicates { previous, current in
            previous.elementsEqual(current) { prior, attachment in
                prior.id == attachment.id && prior.pairedCompanionUDID == attachment.pairedCompanionUDID && prior.pairedWatchUDID == attachment.pairedWatchUDID
            }
        }
        let permission = Observations { access.localNetwork }.removeDuplicates()
        let devices = combineLatest(attachments, permission).map { devices, granted in Route.inventory(devices, granted: granted) }
        await observe(devices, removed: detach) { udid, routes in
            let direct = routes.first?.link
            switch direct {
            case let device? where device.interface != .companion && !self.all.contains(where: { $0.mobile?.udid == udid }): self.receive(device, battery: nil)
            default: break
            }
            await chain(CollectionOfOne(()).async, self.refreshes()).prefix { _ in !Task.isCancelled }.forEach { _ in await self.read(routes, for: udid) }
        }
        await requests
    }

    private func read(_ routes: [Route], for udid: String) async {
        var failure: HostError?
        var attached: MobileDevice?
        var attempts = routes.async.makeAsyncIterator()
        while let route = await attempts.next(isolation: #isolation) {
            do throws(HostError) {
                let (device, result) = try await route.read(until: .now + timing.connection)
                try HostError.checkCancellation()
                attached = attached ?? device
                let battery = try result.get()
                receive(device, battery: battery)
                return
            } catch .cancelled { return } catch { failure = HostError([failure, error]) }
        }
        switch failure {
        case let error? where !Task.isCancelled:
            report(error)
            switch attached ?? routes.first?.link {
            case let device? where attached != nil || device.interface != .companion: receive(device, battery: nil)
            default: detach(udid)
            }
        default: break
        }
    }

    private func receive(_ device: MobileDevice, battery: MobileDevice.Battery?) {
        device.identityIssues.forEach(report)
        let identities = Set([Device.Identity.mobile(device.udid), device.bluetoothAddress.map(Device.Identity.address)].compactMap(\.self))
        var row = identify(identities, kind: device.kind, name: device.name)
        row.mobile = device
        let sample = battery.flatMap { value in
            value.percentage.map { Battery(part: .single, source: .mobile, date: value.observedAt, level: Double($0), resolution: 1, charging: value.isCharging, lowWarningLevel: nil) }
        }
        row.receive([sample].compactMap(\.self), from: .mobile)
        publish(row)
        switch device.pairedWatchUDID {
        case let udid? where !udid.isEmpty && !all.contains(where: { $0.record.identities.contains(.mobile(udid)) }): publish(identify([.mobile(udid)], kind: .watch, name: nil))
        default: break
        }
    }

    private func detach(_ udid: String) {
        switch all.first(where: { $0.mobile?.udid == udid }) {
        case let row?:
            update(row.id) { device in
                device.mobile = nil
                device.receive([], from: .mobile)
            }
        case nil: break
        }
    }

    // --- [LOCAL NETWORK]

    private func observeNetworkRequests(_ access: Access) async {
        let services = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        await observeLatest(access.networkRequests) { _ in
            switch services?.first {
            case nil: access.networkStatus(.unavailable)
            case let service?:
                let browser = NetworkBrowser(for: .bonjour(service)).onStateUpdate { @MainActor _, state in
                    switch state {
                    case .waiting(let error), .failed(let error):
                        switch Permission.localNetworkStatus(error: error) {
                        case let status?: access.networkStatus(status)
                        case nil: self.report(error)
                        }
                    default: break
                    }
                }
                do {
                    try await browser.run { @MainActor endpoints in
                        switch endpoints.first {
                        case .some where !Task.isCancelled: access.networkStatus(.granted)
                        default: break
                        }
                    }
                } catch { self.report(error) }
            }
        }
    }
}

nonisolated extension MobileDevice {
    fileprivate var kind: Device.Kind {
        switch deviceClass {
        case .known(.phone): .phone
        case .known(.tablet): .tablet
        case .known(.watch): .watch
        default: interface == .companion ? .watch : .other
        }
    }
}
