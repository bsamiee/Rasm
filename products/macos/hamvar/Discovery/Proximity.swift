private import Algorithms
private import AsyncAlgorithms
private import Concurrency
private import Encoding
private import Foundation
private import HIDDevices
private import Host
private import IdentifiedCollections
private import Observation
private import Privacy
private import PrivacyUI
private import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Devices {

    // --- [CONNECTED_PERIPHERALS]

    func observePeripherals() async {
        let links = Observations { [self] in Set(all.compactMap { row in row.pairing?.isConnected == true || !row.interfaces.isEmpty ? row.id : nil }) }.removeDuplicates().map { _ in () }
        defer { clear(.gatt) { $0.gatt != nil } }
        await BluetoothPeripheral.connectionChanges(refreshingOn: merge(links, wakes), within: timing.request).prefix { _ in !Task.isCancelled }.forEach { result in
            switch result {
            case .success(.connected(let peripheral)): self.receive(.connected(peripheral))
            case .success(.disconnected(let id)): self.clear(.gatt) { $0.gatt == id }
            case .failure(let error): self.session?.report(error)
            }
        }
    }

    private func receive(_ source: Accessory.Source, at date: Date = .now, recordingBattery: Bool = true) {
        let accessory = Accessory(source)
        accessory.issues.uniqued().forEach { session?.report($0) }
        receive(.init(accessory, recordingBattery: recordingBattery), at: date)
    }

    // --- [NEARBY_ACCESSORIES]

    func observeNearby() async {
        defer { clear(.proximity) { $0.advertisement != nil } }
        await BluetoothPeripheral.discoveries(timing.scan).prefix { _ in !Task.isCancelled }.forEach { result in
            switch result {
            case .success(.discovered(let sample, let pairing)): self.receive(.advertisement(sample, pairing: pairing), at: sample.observedAt)
            case .success(.lost(let sample)): self.clear(.proximity, at: sample.observedAt) { $0.advertisement?.peripheral.id == sample.peripheral.id }
            case .failure(let error): self.session?.report(error)
            }
        }
    }

    // --- [MOBILE_DEVICES]

    func observeMobile(_ access: Access) async {
        let allowed = Observations { access.permissions[.localNetwork()]?.canAdvanceSetup == true }.removeDuplicates()
        await MobileDevice.readings(overNetwork: allowed, refreshingOn: wakes, within: timing.connection).forEach { result in
            switch result {
            case .success(.attached(let device)): receive(.mobile(device), recordingBattery: false)
            case .success(.updated(let device)):
                let accessory = Accessory(.mobile(device))
                accessory.issues.uniqued().forEach { session?.report($0) }
                let watch = device.pairedWatchUDID.map { DeviceInventory<Device.ID>.Observation(identities: [.mobile($0)], category: .watch) }
                [DeviceInventory<Device.ID>.Observation(accessory), watch].compactMap(\.self).forEach { receive($0) }
            case .success(.detached(let id)): clear(.mobile) { $0.mobile?.udid == id }
            case .failure(let error): session?.report(error)
            }
        }
    }
}
