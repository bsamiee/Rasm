internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private func attachment(_ udid: String, _ interface: Accessory.Transport, phone: String? = nil, watch: String? = nil) -> MobileDevice.Attachment {
    MobileDevice.Attachment(connection: nil, udid: udid, interface: interface, pairedCompanionUDID: phone, pairedWatchUDID: watch)
}

private func power(_ domain: [String: Any]) throws(HostError) -> MobileDevice.Power { try MobileDevice.Power(domain, query: .mobileBattery("tests"), observedAt: .testEpoch) }

// --- [TESTS] ---------------------------------------------------------------------------

struct MobileDeviceTests {

    // --- [ROUTES]

    @Test(arguments: [false, true]) func localRoutesPrecedeNetworkRegardlessOfArrivalOrder(network: Bool) throws {
        let links = [attachment("phone", .network), attachment("tablet", .direct), attachment("phone", .usb), attachment("future", .mobile(41))]
        let devices = MobileDevice.devices(at: links, overNetwork: network)
        expectNoDifference(devices.map(\.udid), ["phone", "tablet"])
        let phone = try #require(devices.first)
        expectNoDifference(phone.routes.map(\.interface), network ? [.usb, .network] : [.usb])
        #expect(phone.isAttached)
        let accessory = Accessory(.mobile(phone))
        #expect(accessory.isConnected == true)
        expectNoDifference(accessory.transports, network ? [.usb, .network] : [.usb])
        #expect(phone.route == nil)
    }

    @Test func aNetworkRouteAloneIsNotEvidenceOfPhysicalProximity() throws {
        let phone = try #require(MobileDevice.devices(at: [attachment("phone", .network)], overNetwork: true).first)
        let accessory = Accessory(.mobile(phone))
        expectNoDifference(accessory.transports, [.network])
        #expect(accessory.isAvailable == true)
        #expect(accessory.isConnected == nil)
        #expect(accessory.isNearby == nil)
    }

    @Test func distinctCompanionRoutesKeepTheTransportOfTheirPhone() throws {
        let links = [attachment("phone", .network), attachment("phone", .usb), attachment("watch", .companion, phone: "phone")]
        let watch = try #require(MobileDevice.devices(at: links, overNetwork: true).last)
        #expect(watch.udid == "watch")
        #expect(Accessory(.mobile(watch)).kind == .watch)
        #expect(!watch.isAttached)
        let accessory = Accessory(.mobile(watch))
        expectNoDifference(accessory.transports, [.companion])
        #expect(accessory.isConnected == nil)
        #expect(accessory.isNearby == nil)
        expectNoDifference(watch.routes.map(\.companionUDID), ["phone", "phone"])
        expectNoDifference(watch.routes.map(\.transport), [.usb, .network])
    }

    @Test func aWatchNeedsAnAvailablePhoneWithConsistentPairingEvidence() {
        let phones = [attachment("first", .usb, watch: "other"), attachment("second", .network, watch: "watch")]
        let watch = attachment("watch", .companion)
        let hidden = MobileDevice.devices(at: phones + [watch], overNetwork: false)
        let shown = MobileDevice.devices(at: phones + [watch], overNetwork: true)
        let conflict = MobileDevice.devices(at: phones + [attachment("watch", .companion, phone: "first")], overNetwork: true)
        expectNoDifference(hidden.map(\.udid), ["first"])
        expectNoDifference(shown.last?.routes.map(\.companionUDID), ["second"])
        expectNoDifference(conflict.map(\.udid), ["first", "second"])
        let invalid = [attachment("watch", .companion, phone: "watch"), attachment("watch", .usb)]
        expectNoDifference(MobileDevice.devices(at: invalid, overNetwork: true).first?.interfaces, [.usb])
    }

    // --- [POWER]

    @Test func missingCapacityLeavesPowerFactsAvailable() throws {
        let facts = try power(["ExternalConnected": true, "FullyCharged": false])
        #expect(facts.battery == nil)
        expectNoDifference([facts.isExternallyPowered, facts.isFullyCharged, facts.isChargeCapable], [true, false, nil])
    }

    @Test(arguments: [0, 61, 100]) func percentageAndChargingAreIndependent(level: Int) throws {
        let sample = try #require(try power(["BatteryCurrentCapacity": level, "BatteryIsCharging": true, "FullyCharged": false]).battery)
        #expect(sample.level == Double(level))
        #expect(sample.isCharging == true)
        #expect(sample.status.isCharged == false)
        #expect(sample.part == .single)
        #expect(try power(["BatteryCurrentCapacity": level]).battery?.isCharging == nil)
    }

    @Test(arguments: [-1, 101]) func aLevelPastItsLimitsIsAFailure(level: Int) {
        #expect(throws: HostError.outOfRange(.mobileBattery("tests"), Double(level))) { try power(["BatteryCurrentCapacity": level]) }
    }
}
