public import CoreHID
public import Encoding
internal import Foundation
internal import IOKit.hid
internal import IOKit.hidsystem

// --- [MODELS] --------------------------------------------------------------------------

public struct HIDKeyUsage: RawRepresentable, Hashable, Codable, Sendable {
    // --- [USAGES]

    public static let escape = Self(.keyboardEscape)
    public static let capsLock = Self(.keyboardCapsLock)
    public static let f18 = Self(.keyboardF18)
    public static let f19 = Self(.keyboardF19)
    public static let f20 = Self(.keyboardF20)
    public static let rightControl = Self(.keyboardRightControl)

    private let page: UInt16
    private let usage: UInt16

    public var hidUsage: HIDUsage { HIDUsage(page: page, usage: usage) }

    public init(_ usage: HIDUsage.KeyboardOrKeypadUsage) { (page, self.usage) = (HIDUsage.keyboardOrKeypad(usage).page, usage.rawValue) }

    public init?(hidUsage: HIDUsage) {
        switch hidUsage.usage {
        case let usage?: (page, self.usage) = (hidUsage.page, usage)
        case nil: return nil
        }
    }

    // --- [ENCODING]

    public var rawValue: UInt64 { UInt64(page) << 32 | UInt64(usage) }

    public init?(rawValue: UInt64) {
        switch (UInt16(exactly: rawValue >> 32), UInt16(exactly: UInt32(truncatingIfNeeded: rawValue))) {
        case let (page?, usage?): (self.page, self.usage) = (page, usage)
        case (nil, _), (_, nil): return nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        self =
            switch Self(rawValue: try value.decode(UInt64.self)) {
            case let usage?: usage
            case nil: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected a HID usage page and usage")
            }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public enum UserKeyMappings {
    // --- [SCOPE]

    public struct KeyboardService: Identifiable, Sendable {
        public struct ID: RawRepresentable, Hashable, Sendable {
            public let rawValue: UInt64

            public init(rawValue: UInt64) { self.rawValue = rawValue }
        }

        public let id: ID
        public let productName: String?
        public let transport: String?
    }

    public enum Scope: Sendable {
        case session
        case keyboard(KeyboardService.ID)
    }

    public static func keyboardServices() throws(DomainError<KeyboardReason>) -> [KeyboardService] {
        try keyboards(on: client()).map { id, service in
            KeyboardService(
                id: id, productName: IOHIDServiceClientCopyProperty(service, kIOHIDProductKey as CFString) as? String,
                transport: IOHIDServiceClientCopyProperty(service, kIOHIDTransportKey as CFString) as? String)
        }.sorted(using: KeyPathComparator(\.id.rawValue))
    }

    // --- [MAPPINGS]

    public struct Change: Sendable {
        public let expected: [HIDKeyUsage]
        public let replacement: [HIDKeyUsage]

        public init(expected: [HIDKeyUsage], replacement: [HIDKeyUsage]) { (self.expected, self.replacement) = (expected, replacement) }
    }

    public struct Snapshot: Sendable {
        public let destinations: [HIDKeyUsage: [HIDKeyUsage]]
        public let hasPublishedProperty: Bool
    }

    public static func snapshot(for sources: Set<HIDKeyUsage>, in scope: Scope = .session) throws(DomainError<KeyboardReason>) -> Snapshot {
        let current = try target(in: scope).read()
        return Snapshot(destinations: try destinations(for: sources, in: current ?? []), hasPublishedProperty: current != nil)
    }

    public static func destinations(for sources: Set<HIDKeyUsage>, in scope: Scope = .session) throws(DomainError<KeyboardReason>) -> [HIDKeyUsage: [HIDKeyUsage]] {
        try snapshot(for: sources, in: scope).destinations
    }

    public static func replace(_ changes: [HIDKeyUsage: Change], in scope: Scope = .session) throws(DomainError<KeyboardReason>) {
        let target = try changes.isEmpty ? nil : target(in: scope)
        switch target {
        case let target?:
            let entries = try target.read()
            let current = try destinations(for: Set(changes.keys), in: entries ?? [])
            let ordered = changes.sorted(using: KeyPathComparator(\.key.rawValue))
            switch ordered.first(where: { source, change in current[source, default: []] != change.expected }) {
            case let (source, _)?: throw .init(subject: "HID usage \(source.rawValue) changed while replacing its user mapping", reason: .ioKit(OSStatus(kIOReturnBusy)))
            case nil:
                let edited = ordered.filter { _, change in change.expected != change.replacement }
                switch edited.first {
                case .some:
                    let sources = Set(edited.map(\.key))
                    let untouched = (entries ?? []).filter { !(source(of: $0).map(sources.contains) ?? false) }
                    let replacement = edited.flatMap { source, change in change.replacement.map { [sourceKey: source.rawValue, destinationKey: $0.rawValue] } }
                    try target.replace(entries, with: untouched + replacement)
                case nil: break
                }
            }
        case nil: break
        }
    }

    // --- [IOKIT]

    private static let property = kIOHIDUserKeyUsageMapKey as CFString
    private static let sourceKey = kIOHIDKeyboardModifierMappingSrcKey
    private static let destinationKey = kIOHIDKeyboardModifierMappingDstKey

    @MainActor private enum Target {
        case session(IOHIDEventSystemClient)
        case keyboard(IOHIDServiceClient)

        func read() throws(DomainError<KeyboardReason>) -> [Any]? {
            let value =
                switch self {
                case .session(let client): IOHIDEventSystemClientCopyProperty(client, property)
                case .keyboard(let service): IOHIDServiceClientCopyProperty(service, property)
                }
            return switch value {
            case nil: nil
            case let entries as [Any]: entries
            case .some: throw .init(subject: kIOHIDUserKeyUsageMapKey, reason: .ioKit(OSStatus(kIOReturnBadArgument)))
            }
        }

        func replace(_ previous: [Any]?, with replacement: [Any]) throws(DomainError<KeyboardReason>) {
            switch (previous, try read()) {
            case (nil, nil): break
            case (let previous?, let latest?) where CFEqual(previous as CFArray, latest as CFArray): break
            default: throw .init(subject: "\(kIOHIDUserKeyUsageMapKey) changed before replacement", reason: .ioKit(OSStatus(kIOReturnBusy)))
            }
            let accepted =
                switch self {
                case .session(let client): IOHIDEventSystemClientSetProperty(client, property, replacement as CFArray)
                case .keyboard(let service): IOHIDServiceClientSetProperty(service, property, replacement as CFArray)
                }
            switch (accepted, try read().map { CFEqual($0 as CFArray, replacement as CFArray) }) {
            case (true, true?): break
            case (true, nil): throw .init(subject: "\(kIOHIDUserKeyUsageMapKey) replacement could not be read back", reason: .ioKit(OSStatus(kIOReturnNotReadable)))
            case (true, false?), (false, true?): throw .init(subject: "\(kIOHIDUserKeyUsageMapKey) replacement and readback disagree", reason: .ioKit(OSStatus(kIOReturnBusy)))
            case (false, nil), (false, false?): throw .init(subject: "\(kIOHIDUserKeyUsageMapKey) replacement was rejected", reason: .ioKit(OSStatus(kIOReturnError)))
            }
        }
    }

    private static func target(in scope: Scope) throws(DomainError<KeyboardReason>) -> Target {
        let client = try client()
        return switch scope {
        case .session: .session(client)
        case .keyboard(let id):
            switch try keyboards(on: client).first(where: { $0.id == id }) {
            case let keyboard?: .keyboard(keyboard.service)
            case nil: throw .init(subject: "keyboard service \(id.rawValue)", reason: .absent)
            }
        }
    }

    private static func client() throws(DomainError<KeyboardReason>) -> IOHIDEventSystemClient {
        switch IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault) as IOHIDEventSystemClient? {
        case let client?: client
        case nil: throw .init(subject: "HID event system client", reason: .absent)
        }
    }

    private static func keyboards(on client: IOHIDEventSystemClient) throws(DomainError<KeyboardReason>) -> [(id: KeyboardService.ID, service: IOHIDServiceClient)] {
        switch IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] {
        case let services?:
            services.compactMap { service in
                let page = UInt32(kHIDPage_GenericDesktop)
                let keyboard = [kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad].contains { usage in IOHIDServiceClientConformsTo(service, page, UInt32(usage)) != 0 }
                let id = IOHIDServiceClientGetRegistryID(service) as? UInt64
                return keyboard ? id.map { (KeyboardService.ID(rawValue: $0), service) } : nil
            }
        case nil: throw .init(subject: "HID keyboard services", reason: .absent)
        }
    }

    private static func destinations(for sources: Set<HIDKeyUsage>, in entries: [Any]) throws(DomainError<KeyboardReason>) -> [HIDKeyUsage: [HIDKeyUsage]] {
        let pairs = try entries.map { entry throws(DomainError<KeyboardReason>) -> (source: HIDKeyUsage, destination: HIDKeyUsage)? in
            switch source(of: entry) {
            case let source? where sources.contains(source):
                switch ((entry as? [String: Any])?[destinationKey] as? UInt64).flatMap(HIDKeyUsage.init(rawValue:)) {
                case let destination?: (source, destination)
                case nil: throw .init(subject: "HID usage \(source.rawValue) has an invalid mapping destination", reason: .ioKit(OSStatus(kIOReturnBadArgument)))
                }
            default: nil
            }
        }
        return Dictionary(grouping: pairs.compactMap(\.self), by: \.source).mapValues { pairs in pairs.map(\.destination) }
    }

    private static func source(of entry: Any) -> HIDKeyUsage? { ((entry as? [String: Any])?[sourceKey] as? UInt64).flatMap(HIDKeyUsage.init(rawValue:)) }
}
