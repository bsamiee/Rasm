private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import Files
private import Foundation
private import HIDDevices
internal import Host
private import Hosting
private import IdentifiedCollections
private import Tagged
private import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

private struct DeviceNotice {
    private struct Scope: Encodable {
        let device: Device.ID
        var part: BatteryLevel.Part?
    }

    let name: String
    let content = UNMutableNotificationContent()
    private let scope: Scope

    private init(_ scope: Scope, name: String, title: String, body: String) {
        (self.scope, self.name) = (scope, name)
        (content.threadIdentifier, content.title, content.body) = (scope.device.rawValue.uuidString, title, body)
    }

    init(firmware: HIDPP.Firmware.Revision, of device: Device) {
        self.init(Scope(device: device.id), name: firmware.description, title: device.name, body: String(localized: "Firmware updated to \(device.firmwareVersion ?? firmware.description)"))
    }

    init(_ battery: Battery, of device: Device, body: String, sound: URL?, level: UNNotificationInterruptionLevel = .active) {
        self.init(Scope(device: device.id, part: battery.part), name: battery.date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), title: battery.title(for: device), body: body)
        (content.sound, content.interruptionLevel) = (sound.map { UNNotificationSound(named: .init(rawValue: $0.lastPathComponent)) }, level)
    }

    func schedule(through delivery: NotificationDelivery?) async throws(any Error) {
        let identifier = try String(decoding: JSONEncoder(outputFormatting: [.sortedKeys]).encode(scope), as: UTF8.self)
        try await delivery?.schedule([(name, content, nil)], in: identifier)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HUDController {
    func observeDevices(in session: Session) async {
        let changes = session.devices.changes.stream(initial: session.devices.all.map { (nil, $0) })
        await changes.prefix { _ in !Task.isCancelled }.forEach { previous, device in
            let isLeaving = device.isLidClosed == true || device.connection == .away || previous?.proximity != nil && device.proximity == nil
            withdraw { request in
                switch request.content {
                case .device(let shown): shown.id == device.id && request.event == .nearby && (isLeaving || previous.map { $0.isConnected != device.isConnected } == true)
                case .low(let shown, _): shown.id == device.id && !request.isEnabled(in: session)
                case .label, .meter, .track: false
                }
            }
            present(device.event(since: previous).map { HUDRequest(.device(device), event: $0) })
            let alerts = alerts(for: device, since: previous, in: session)
            alerts.compactMap(\.hud).forEach { present($0) }
            await alerts.compactMap(\.notice).async.forEach { notice in do { try await notice.schedule(through: notices) } catch { session.report(error) } }
        }
    }

    private func alerts(for device: Device, since previous: Device?, in session: Session) -> [(hud: HUDRequest?, notice: DeviceNotice?)] {
        let settings = session.settings.indicators
        let isAllowed = !session.integrations.silenced.alerts
        let firmware: DeviceNotice? =
            switch (previous?.firmware, device.firmware) {
            case (let prior?, let version?) where isAllowed && settings.firmware && prior != version: DeviceNotice(firmware: version, of: device)
            default: nil
            }
        let batteries = device.currentParts.compactMap { battery -> (HUDRequest?, DeviceNotice?)? in
            let marks = session.store.devices.alerts(for: device.id, battery: battery)
            switch marks.crossing(from: previous?.reading(for: battery.part), to: battery) {
            case .low where isAllowed && settings.alert == .notification:
                return (nil, DeviceNotice(battery, of: device, body: String(localized: "Low battery · \(battery.percent)"), sound: settings.sound, level: .timeSensitive))
            case .low where isAllowed: return (HUDRequest(.low(device, battery)), nil)
            case .charged where isAllowed && settings.charged: return (nil, DeviceNotice(battery, of: device, body: String(localized: "Charged to \(battery.percent)"), sound: settings.sound))
            case .low, .charged, nil: return nil
            }
        }
        let update: [(HUDRequest?, DeviceNotice?)] = firmware.map { [(nil, $0)] } ?? []
        return update + batteries
    }
}

extension Device {
    var currentParts: [Battery] { Battery.parts(in: batteries, isStale: \.isStale).filter { !$0.isStale } }
    var freshBattery: Battery? { battery.flatMap { $0.isStale ? nil : $0 } ?? currentParts.first }
    var listeningMode: AudioDevice.ListeningMode? { entry.listening?.current?.success }

    fileprivate func event(since previous: Device?) -> HUDSettings.Event? {
        switch (previous?.proximity?.placement, entry.proximity?.placement) {
        case (let prior?, let current?) where prior.areBothInCase && !current.areBothInCase || prior.hasEarbudInCase && !current.hasEarbudInCase: .removed
        case _ where isLidClosed == false && previous?.isLidClosed != false: .nearby
        case _ where previous.map { $0.isConnected != self.entry.isConnected } == true: entry.isConnected ? .connected : .disconnected
        case _ where listeningMode != nil && previous?.listeningMode != nil && listeningMode != previous?.listeningMode: .listening
        case (.some, _), (nil, _): nil
        }
    }
}

extension Battery { func isLow(for id: Device.ID, in settings: DeviceSettings) -> Bool { settings.alerts(for: id, battery: self).isLow(self) } }
