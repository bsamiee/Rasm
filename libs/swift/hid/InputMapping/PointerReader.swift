internal import Algorithms
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
internal import Pointer
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension KeyboardRemapper {
    struct PointerReader: Sendable {
        enum Input: Sendable {
            case event(PhysicalEvent)
            case stick(UUID, StickMotion.Role, component: Int, value: Double, time: Duration)
        }

        fileprivate enum Control: Sendable {
            case button(MouseButton)
            case travel(wheel: Bool, component: Int)
            case stick(StickMotion.Role, component: Int, range: ClosedRange<Double>)
            case hat(lowest: Int)
        }

        private static let directions: [(usage: HIDUsage.GenericDesktopUsage, positions: Set<Int>)] = [(.dPadUp, [7, 0, 1]), (.dPadRight, [1, 2, 3]), (.dPadDown, [3, 4, 5]), (.dPadLeft, [5, 6, 7])]

        let device: UUID?
        private let controls: [HIDConnection.Element.ID: Control]
        private var hat: [HIDUsage.GenericDesktopUsage] = []

        static func access(device: Device?, filtering idle: [DevicePattern], capacity: Int) -> HIDConnection.Access<Self> {
            let select: @Sendable (HIDConnection.Descriptor, [HIDConnection.Element]) throws(DeviceError) -> (selection: HIDConnection.Selection, prepared: Self) = {
                descriptor, elements throws(DeviceError) in
                try DeviceError.require(descriptor.isVirtual != true && descriptor.transport != .virtual, .excluded)
                let isPad = descriptor.identity.categories.contains(.controller)
                let isNoisy = idle.contains { $0.matches(RuleContext.Device(interfaces: [descriptor.identity])) }
                let inputs = isNoisy ? [] : elements.filter { $0.type == .input }
                let controls = Dictionary(uniqueKeysWithValues: inputs.compactMap { element in Control(element, isPad: isPad).map { (element.id, $0) } })
                try DeviceError.require(!controls.isEmpty, .unsupportedReport)
                return (.init(capacity: capacity, elements: Array(controls.keys)), Self(device: device?.id, controls: controls))
            }
            return device == nil ? .observing(select) : .seized(select)
        }

        private init(device: UUID?, controls: [HIDConnection.Element.ID: Control]) { (self.device, self.controls) = (device, controls) }

        mutating func read(_ packet: [HIDConnection.Value], reference: UInt64) throws(DeviceError) -> [Input] {
            try packet.chunked(on: \.timestamp).map { stamp, values throws(DeviceError) in
                let time = try DeviceError.require(stamp.uptime(), or: .inputLost)
                let readings = try values.map { value throws(DeviceError) in
                    try (
                        control: DeviceError.require(controls[value.id], or: .unsupportedReport),
                        value: DeviceError.require((value.logicalValue ?? value.integerValue).flatMap(Int.init(exactly:)), or: .inputLost)
                    )
                }
                let switches = readings.flatMap { inputs(from: $0.control, value: $0.value, at: time, reference: reference) }
                return switches + motions(of: readings, at: time, reference: reference)
            }.flatMap(\.self)
        }

        private func event(_ trigger: Trigger, _ edge: PhysicalEvent.Edge, at time: Duration, delta: SIMD2<Double> = .zero, value: Int = 1, reference: UInt64) -> Input {
            .event(PhysicalEvent(trigger: trigger, edge: edge, timestamp: time, device: device, delta: delta, instance: reference, integerValue: value))
        }

        private mutating func inputs(from control: Control, value: Int, at time: Duration, reference: UInt64) -> [Input] {
            switch control {
            case .button(let button): return [event(.button(button), value == 0 ? .up : .down, at: time, value: value, reference: reference)]
            case .travel: return []
            case .stick(let role, let component, let range):
                let level = (Double(value) - range.lowerBound) / (range.upperBound - range.lowerBound) * 2 - 1
                return device.map { [.stick($0, role, component: component, value: level, time: time)] } ?? []
            case .hat(let lowest):
                let pressed = Self.directions.filter { $0.positions.contains(value - lowest) }.map(\.usage)
                let previous = exchange(&hat, with: pressed)
                let released = previous.filter { !pressed.contains($0) }.map { event(Trigger(.genericDesktop($0)), .up, at: time, reference: reference) }
                return released + pressed.filter { !previous.contains($0) }.map { event(Trigger(.genericDesktop($0)), .down, at: time, reference: reference) }
            }
        }

        private func motions(of readings: [(control: Control, value: Int)], at time: Duration, reference: UInt64) -> [Input] {
            let travels = readings.compactMap { reading -> (isWheel: Bool, delta: SIMD2<Double>)? in
                switch reading.control {
                case .travel(true, let component): (true, component == 0 ? [Double(reading.value), 0] : [0, -Double(reading.value)])
                case .travel(false, let component): (false, component == 0 ? [Double(reading.value), 0] : [0, Double(reading.value)])
                case .button, .stick, .hat: nil
                }
            }
            return [false, true].flatMap { isWheel -> [Input] in
                let delta = travels.lazy.filter { $0.isWheel == isWheel }.map(\.delta).reduce(.zero, +)
                let trigger: Trigger = isWheel ? .wheel(ScrollAxis(dominantIn: delta)) : .movement
                return delta == .zero ? [] : [event(trigger, .change, at: time, delta: delta, reference: reference)]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyboardRemapper.PointerReader.Control {
    init?(_ element: HIDConnection.Element, isPad: Bool) {
        let range = element.logicalMinimum.flatMap { low in element.logicalMaximum.flatMap { high in low < high ? Double(low)...Double(high) : nil } }
        switch (element.usage, element.isRelative, MouseButton(element.usage), range) {
        case (_, _, let button?, _): self = .button(button)
        case (.genericDesktop(.x), true, _, _): self = .travel(wheel: false, component: 0)
        case (.genericDesktop(.y), true, _, _): self = .travel(wheel: false, component: 1)
        case (.consumer(.acPan), true, _, _): self = .travel(wheel: true, component: 0)
        case (.genericDesktop(.wheel), true, _, _): self = .travel(wheel: true, component: 1)
        case (.genericDesktop(.x), _, _, let range?) where isPad: self = .stick(.movement, component: 0, range: range)
        case (.genericDesktop(.y), _, _, let range?) where isPad: self = .stick(.movement, component: 1, range: range)
        case (.genericDesktop(.z), _, _, let range?) where isPad: self = .stick(.wheels, component: 0, range: range)
        case (.genericDesktop(.rz), _, _, let range?) where isPad: self = .stick(.wheels, component: 1, range: range)
        case (.genericDesktop(.hatSwitch), _, _, _) where isPad: self = .hat(lowest: element.logicalMinimum.flatMap(Int.init(exactly:)) ?? 0)
        default: return nil
        }
    }
}
