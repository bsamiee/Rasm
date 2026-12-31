@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

func feature(_ id: String, at index: String, version: String = "00") -> Exchange { "11 FF 00 0t \(id) > 11 FF 00 0t \(index) 00 \(version)" }

// --- [MICE]

let bluetoothMouse = device(0x046D, 0xB034, usage: (0xFF43, 0x0202), input: [0x11: 20], output: [0x11: 20], serial: "A")
let directMouse: [Exchange] = ["11 FF 00 1t 00 00 nn > 11 FF 00 1t 02 01 nn", "11 FF 00 0t 1D 4B > 11 FF 00 0t 04"]
let shortMouse: [Exchange] = ["10 FF 00 1t 00 00 nn > 10 FF 00 1t 02 01 nn", "10 FF 00 0t 1D 4B > 10 FF 00 0t 04"]

func usbMouse(_ productID: UInt32 = 0xC08B) -> HIDConnection.Descriptor {
    device(0x046D, productID, input: [0x10: 7, 0x11: 20], output: [0x10: 7, 0x11: 20], interface: 2, serial: "A")
}

// --- [RECEIVERS]

let unifying = usbMouse(0xC52B)
let receiverInformation: Exchange = "10 FF 83 B5 03 > 11 FF 83 B5 03 12 34 56 78 00 02"
let firstPairing: [Exchange] = [
    "10 FF 83 B5 20 > 11 FF 83 B5 20 04 08 40 82 00 00 02", "10 FF 83 B5 30 > 11 FF 83 B5 30 11 22 33 44 12 34 56 78 A1", "10 FF 83 B5 40 > 11 FF 83 B5 40 03 4D 58 32"
]
let secondPairing: [Exchange] = [
    "10 FF 83 B5 21 > 11 FF 83 B5 21 05 08 40 82 00 00 02", "10 FF 83 B5 31 > 11 FF 83 B5 31 AA BB CC DD 12 34 56 78 A2", "10 FF 83 B5 41 > 11 FF 83 B5 41 03 4D 58 33"
]
let unifyingSlots = [receiverInformation] + firstPairing + secondPairing
let confirmSecond: [Exchange] = secondPairing.prefix(2) + unitEvidence(2)
let (secondGone, secondOffline, secondOnline) = ("10 02 40 02", "10 02 41 04 42 82 40", "10 02 41 04 02 82 40")

func unitEvidence(_ position: Int) -> [Exchange] {
    ["10 0\(position) 00 0t 00 03 > 10 0\(position) 00 0t 02 00 04", "10 0\(position) 02 0t > 11 0\(position) 02 0t 03 12 34 56 0\(position) 00 0D 12 34 56 78 9A BC 07 01 00"]
}

func reach(_ position: Int) -> [Exchange] {
    ["10 0\(position) 00 1t 00 00 nn > 10 0\(position) 00 1t 02 01 nn", "10 0\(position) 00 0t 1D 4B > 10 0\(position) 00 0t 04"] + unitEvidence(position)
}
