private import AppKit
private import AsyncAlgorithms
private import Concurrency
private import Foundation
internal import Host
private import Hosting
private import IdentifiedCollections
private import Tagged
private import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

private enum Notice {
    case low(Battery.Part)
    case charged(Battery.Part)
    case firmware(String)

    func request(for device: Device, with preferences: Preferences) -> (scope: String, name: String, content: UNNotificationContent)? {
        let settings = preferences.indicators
        let content = UNMutableNotificationContent()
        let id = device.id.rawValue.uuidString
        content.threadIdentifier = id
        switch self {
        case .low(let part), .charged(let part):
            return device.currentParts.first { $0.part == part }.flatMap { battery in
                content.title = battery.title(for: device)
                content.sound = settings.sound.map { UNNotificationSound(named: .init(rawValue: "\($0.rawValue).aiff")) }
                switch self {
                case .low where settings.alert == .notification && battery.isLow(for: device.id, in: preferences.devices):
                    content.body = String(localized: "Low battery · \(battery.percent)")
                    content.interruptionLevel = .timeSensitive
                case .charged where settings.charged && preferences.devices.alerts(for: device.id, battery: battery).charged.map({ battery.level >= $0 }) == true:
                    content.body = String(localized: "Charged to \(battery.percent)")
                default: return nil
                }
                return ("\(id).\(part.rawValue)", String(battery.date.timeIntervalSinceReferenceDate), content)
            }
        case .firmware(let version) where settings.firmware && device.firmware == version:
            content.title = device.name
            content.body = String(localized: "Firmware updated to \(version)")
            return ("\(id).firmware", version, content)
        case .firmware: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Indicators {
    func observeDevices(in session: Session) async {
        await session.devices.transitions().prefix { _ in !Task.isCancelled }.forEach { previous, device in
            let changed = previous.map { $0.isConnected != device.isConnected } == true
            withdraw { indicator in
                switch indicator.content {
                case .device(let shown) where shown.id == device.id && indicator.event == .nearby:
                    changed || device.isLidClosed == true || device.connection == .away || previous?.proximity != nil && device.proximity == nil
                case .low(let shown, _) where shown.id == device.id: !indicator.isEnabled(in: session)
                default: false
                }
            }
            let event: IndicatorSettings.Event? =
                switch (previous?.proximity?.placement, device.proximity?.placement) {
                case (let old?, let new?) where old.areBothInCase && !new.areBothInCase || old.hasPodInCase && !new.hasPodInCase: .removed
                case _ where device.isLidClosed == false && previous?.isLidClosed != false: .nearby
                case _ where changed: device.isConnected ? .connected : .disconnected
                case _ where device.listeningMode != nil && previous?.listeningMode != nil && device.listeningMode != previous?.listeningMode: .listening
                default: nil
                }
            present(event.map { .init(.device(device), event: $0) })
            let preferences = session.store.preferences
            let firmware: Notice? =
                switch (previous?.firmware, device.firmware) {
                case (let old?, let version?) where old != version && preferences.indicators.firmware: .firmware(version)
                default: nil
                }
            let crossings = device.currentParts.compactMap { battery -> Notice? in
                let marks = preferences.devices.alerts(for: device.id, battery: battery)
                return switch (previous?.reading(for: battery.part), marks.low, marks.charged) {
                case (let prior?, _, _) where prior.isStale || prior.date > battery.date: nil
                case (let prior?, let low?, _) where prior.level > low && battery.level <= low: .low(battery.part)
                case (let prior?, _, let charged?) where preferences.indicators.charged && prior.level < charged && battery.level >= charged: .charged(battery.part)
                default: nil
                }
            }
            await ([firmware].compactMap(\.self) + crossings).async.forEach { notice in
                switch notice {
                case .low(let part) where preferences.indicators.alert != .notification: present(device.reading(for: part).map { .init(.low(device, $0)) })
                default: await deliver(notice, for: device.id, in: session)
                }
            }
        }
    }

    private func deliver(_ notice: Notice, for id: Device.ID, in session: Session) async {
        let allowed = await session.companions.allowsAlerts
        switch (notices, session.devices.all[id: id].flatMap { notice.request(for: $0, with: session.store.preferences) }) {
        case (let notices?, let request?) where allowed && !Task.isCancelled && session.access.notifications:
            do { try await notices.schedule([(request.name, request.content, nil)], in: request.scope) } catch where !Task.isCancelled { session.report(error) } catch {}
        default: break
        }
    }
}

extension Device {
    var currentParts: [Battery] {
        let parts = batteries.filter { !$0.isStale }
        return parts.contains(where: \.part.isEarbud) ? parts.filter { $0.part != .combined } : parts
    }

    var freshBattery: Battery? { battery.flatMap { $0.isStale ? nil : $0 } ?? currentParts.first }
    var listeningMode: AudioDevice.ListeningMode? { try? listening?.current?.get() }
}

extension Battery {
    func isLow(for id: Device.ID, in settings: DeviceSettings) -> Bool { !isStale && settings.alerts(for: id, battery: self).low.map { level <= $0 } == true }

    func title(for device: Device) -> String {
        switch part {
        case .left: String(localized: "\(device.name) Left")
        case .right: String(localized: "\(device.name) Right")
        case .enclosure: String(localized: "\(device.name) Case")
        case .combined, .single: device.name
        }
    }

    var percent: String { (level / 100).formatted(.percent.precision(.fractionLength(0))) }
}

extension IndicatorSettings { @MainActor func playSound() { _ = sound.flatMap { NSSound(named: .init($0.rawValue)) }?.play() } }
