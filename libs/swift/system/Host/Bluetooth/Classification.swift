private import CoreBluetooth
private import Foundation
public import IOBluetooth
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothDevice {
    public enum Kind: Hashable, Sendable {
        case computer
        case phone
        case headset
        case headphones
        case speaker
        case keyboard
        case pointing
        case keyboardAndPointing
        case gamepad
        case joystick
        case watch
    }

    public struct Classification: Hashable, Sendable {
        @MemberwiseInit(.public) public struct Major: RawRepresentable, Hashable, Sendable {
            public static let miscellaneous = Self(rawValue: kBluetoothDeviceClassMajorMiscellaneous)
            public static let computer = Self(rawValue: kBluetoothDeviceClassMajorComputer)
            public static let phone = Self(rawValue: kBluetoothDeviceClassMajorPhone)
            public static let accessPoint = Self(rawValue: kBluetoothDeviceClassMajorLANAccessPoint)
            public static let audioVideo = Self(rawValue: kBluetoothDeviceClassMajorAudio)
            public static let peripheral = Self(rawValue: kBluetoothDeviceClassMajorPeripheral)
            public static let imaging = Self(rawValue: kBluetoothDeviceClassMajorImaging)
            public static let wearable = Self(rawValue: kBluetoothDeviceClassMajorWearable)
            public static let toy = Self(rawValue: kBluetoothDeviceClassMajorToy)
            public static let health = Self(rawValue: kBluetoothDeviceClassMajorHealth)
            public static let unclassified = Self(rawValue: kBluetoothDeviceClassMajorUnclassified)

            public let rawValue: Int
        }

        public struct Minor: Hashable, Sendable {
            public static let desktop = Self(major: .computer, value: kBluetoothDeviceClassMinorComputerDesktopWorkstation)
            public static let server = Self(major: .computer, value: kBluetoothDeviceClassMinorComputerServer)
            public static let laptop = Self(major: .computer, value: kBluetoothDeviceClassMinorComputerLaptop)
            public static let handheld = Self(major: .computer, value: kBluetoothDeviceClassMinorComputerHandheld)
            public static let palmSized = Self(major: .computer, value: kBluetoothDeviceClassMinorComputerPalmSized)
            public static let wearableComputer = Self(major: .computer, value: kBluetoothDeviceClassMinorComputerWearable)
            public static let cellular = Self(major: .phone, value: kBluetoothDeviceClassMinorPhoneCellular)
            public static let cordless = Self(major: .phone, value: kBluetoothDeviceClassMinorPhoneCordless)
            public static let smartphone = Self(major: .phone, value: kBluetoothDeviceClassMinorPhoneSmartPhone)
            public static let voiceGateway = Self(major: .phone, value: kBluetoothDeviceClassMinorPhoneWiredModemOrVoiceGateway)
            public static let isdn = Self(major: .phone, value: kBluetoothDeviceClassMinorPhoneCommonISDNAccess)
            public static let unclassifiedAudio = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioUnclassified)
            public static let headset = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioHeadset)
            public static let handsFree = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioHandsFree)
            public static let microphone = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioMicrophone)
            public static let loudspeaker = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioLoudspeaker)
            public static let headphones = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioHeadphones)
            public static let portableAudio = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioPortable)
            public static let carAudio = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioCar)
            public static let setTopBox = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioSetTopBox)
            public static let hiFi = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioHiFi)
            public static let videoRecorder = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioVCR)
            public static let videoCamera = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioVideoCamera)
            public static let camcorder = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioCamcorder)
            public static let monitor = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioVideoMonitor)
            public static let displayAndSpeaker = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioVideoDisplayAndLoudspeaker)
            public static let videoConferencing = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioVideoConferencing)
            public static let gaming = Self(major: .audioVideo, value: kBluetoothDeviceClassMinorAudioGamingToy)
            public static let joystick = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2Joystick)
            public static let gamepad = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2Gamepad)
            public static let remoteControl = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2RemoteControl)
            public static let sensor = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2SensingDevice)
            public static let digitizer = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2DigitizerTablet)
            public static let cardReader = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2CardReader)
            public static let pen = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2DigitalPen)
            public static let scanner = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2HandheldScanner)
            public static let gesturalInput = Self(major: .peripheral, value: kBluetoothDeviceClassMinorPeripheral2GesturalInputDevice)
            public static let watch = Self(major: .wearable, value: kBluetoothDeviceClassMinorWearableWristWatch)
            public static let pager = Self(major: .wearable, value: kBluetoothDeviceClassMinorWearablePager)
            public static let jacket = Self(major: .wearable, value: kBluetoothDeviceClassMinorWearableJacket)
            public static let helmet = Self(major: .wearable, value: kBluetoothDeviceClassMinorWearableHelmet)
            public static let glasses = Self(major: .wearable, value: kBluetoothDeviceClassMinorWearableGlasses)
            public static let robot = Self(major: .toy, value: kBluetoothDeviceClassMinorToyRobot)
            public static let vehicle = Self(major: .toy, value: kBluetoothDeviceClassMinorToyVehicle)
            public static let doll = Self(major: .toy, value: kBluetoothDeviceClassMinorToyDollActionFigure)
            public static let controller = Self(major: .toy, value: kBluetoothDeviceClassMinorToyController)
            public static let game = Self(major: .toy, value: kBluetoothDeviceClassMinorToyGame)
            public static let bloodPressureMonitor = Self(major: .health, value: kBluetoothDeviceClassMinorHealthBloodPressureMonitor)
            public static let thermometer = Self(major: .health, value: kBluetoothDeviceClassMinorHealthThermometer)
            public static let scale = Self(major: .health, value: kBluetoothDeviceClassMinorHealthScale)
            public static let glucoseMeter = Self(major: .health, value: kBluetoothDeviceClassMinorHealthGlucoseMeter)
            public static let pulseOximeter = Self(major: .health, value: kBluetoothDeviceClassMinorHealthPulseOximeter)
            public static let heartRateMonitor = Self(major: .health, value: kBluetoothDeviceClassMinorHealthHeartRateMonitor)
            public static let healthDisplay = Self(major: .health, value: kBluetoothDeviceClassMinorHealthDataDisplay)

            public let major: Major
            public let value: Int
        }

        @MemberwiseInit(.public) public struct Services: OptionSet, Hashable, Sendable {
            public static let limitedDiscoverable = Self(rawValue: kBluetoothServiceClassMajorLimitedDiscoverableMode)
            public static let positioning = Self(rawValue: kBluetoothServiceClassMajorPositioning)
            public static let networking = Self(rawValue: kBluetoothServiceClassMajorNetworking)
            public static let rendering = Self(rawValue: kBluetoothServiceClassMajorRendering)
            public static let capturing = Self(rawValue: kBluetoothServiceClassMajorCapturing)
            public static let objectTransfer = Self(rawValue: kBluetoothServiceClassMajorObjectTransfer)
            public static let audio = Self(rawValue: kBluetoothServiceClassMajorAudio)
            public static let telephony = Self(rawValue: kBluetoothServiceClassMajorTelephony)
            public static let information = Self(rawValue: kBluetoothServiceClassMajorInformation)

            public let rawValue: Int
        }

        @MemberwiseInit(.public) public struct Peripheral: OptionSet, Hashable, Sendable {
            public static let keyboard = Self(rawValue: kBluetoothDeviceClassMinorPeripheral1Keyboard)
            public static let pointing = Self(rawValue: kBluetoothDeviceClassMinorPeripheral1Pointing)

            public let rawValue: Int
        }

        @MemberwiseInit(.public) public struct Imaging: OptionSet, Hashable, Sendable {
            public static let display = Self(rawValue: kBluetoothDeviceClassMinorImaging1Display)
            public static let camera = Self(rawValue: kBluetoothDeviceClassMinorImaging1Camera)
            public static let scanner = Self(rawValue: kBluetoothDeviceClassMinorImaging1Scanner)
            public static let printer = Self(rawValue: kBluetoothDeviceClassMinorImaging1Printer)

            public let rawValue: Int
        }

        private static let headsetServices = Set([kBluetoothSDPUUID16ServiceClassHeadset, kBluetoothSDPUUID16ServiceClassHeadset_HS].compactMap(\.serviceID))

        public let classOfDevice: UInt32?
        public let serviceClassIDs: Set<BluetoothServiceID>?
        public var major: Major? { minor?.major }
        public let minor: Minor?
        public let services: Services?
        public let peripheral: Peripheral?
        public let imaging: Imaging?

        public init(classOfDevice: UInt32? = nil, serviceClassIDs: Set<BluetoothServiceID>? = nil) {
            let code = classOfDevice == 0 ? nil : classOfDevice
            self.classOfDevice = code
            self.serviceClassIDs = serviceClassIDs
            switch code {
            case let raw? where raw & 0xFF00_0003 == 0:
                let major = Major(rawValue: Int(raw >> 8) & 0x1F)
                let detail = Int(raw >> 2) & 0x3F
                let peripheral = major == .peripheral ? Peripheral(rawValue: detail & kBluetoothDeviceClassMinorPeripheral1Combo) : nil
                let imaging = major == .imaging ? Imaging(rawValue: detail).intersection([.display, .camera, .scanner, .printer]) : nil
                self.peripheral = peripheral
                self.imaging = imaging
                minor = Minor(major: major, value: detail & ~(peripheral?.rawValue ?? imaging?.rawValue ?? 0))
                services = Services(rawValue: Int(raw >> 13))
            default: (minor, services, peripheral, imaging) = (nil, nil, nil, nil)
            }
        }

        public func offers(_ service: SDPServiceClasses) -> Bool? { serviceClassIDs.flatMap { classes in service.serviceID.map(classes.contains) } }

        public var kind: Kind? {
            switch (major, minor) {
            case (.computer?, _): .computer
            case (.phone?, _): .phone
            case (_, .headphones?): .headphones
            case (_, .headset?), (_, .handsFree?): .headset
            case (_, .loudspeaker?): .speaker
            case (_, .gamepad?): .gamepad
            case (_, .joystick?): .joystick
            case (_, .watch?): .watch
            case (.peripheral?, _):
                switch peripheral {
                case let flags? where flags.contains([.keyboard, .pointing]): .keyboardAndPointing
                case .keyboard?: .keyboard
                case .pointing?: .pointing
                default: nil
                }
            case (nil, _), (.miscellaneous?, _), (.unclassified?, _), (_, .unclassifiedAudio?): serviceClassIDs?.isDisjoint(with: Self.headsetServices) == false ? .headset : nil
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IOBluetoothSDPUUID {
    var serviceID: BluetoothServiceID? {
        switch length {
        case MemoryLayout<BluetoothSDPUUID16>.size, MemoryLayout<BluetoothSDPUUID32>.size, MemoryLayout<UInt128>.size: BluetoothServiceID(CBUUID(data: Data(referencing: self)))
        default: nil
        }
    }
}

extension SDPServiceClasses { var serviceID: BluetoothServiceID? { BluetoothSDPUUID16(exactly: rawValue).flatMap { IOBluetoothSDPUUID(uuid16: $0)?.serviceID } } }
