internal import Algorithms
public import HIDDevices
internal import Pointer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MappingDocument.Profile.Options {
    public func settings(for interfaces: Set<HIDConnection.Descriptor.Identity>, isBuiltInKeyboard: Bool) -> KeyboardRemapper.Device.Options? {
        let device = RuleContext.Device(interfaces: interfaces, isBuiltInKeyboard: isBuiltInKeyboard)
        return devices.first { $0.pattern.matches(device) }.map(KeyboardRemapper.Device.Options.init)
    }
}

extension KeyboardRemapper.Options {
    public func applying(_ profile: MappingDocument.Profile.Options, _ global: MappingDocument.Global) -> Self {
        var next = self
        next.standardType = profile.keyboard ?? standardType
        next.policy.ignoresPointers = profile.ignoresPointers
        (next.mouseKeyScale, next.acquisitionDelay) = (profile.mouseKeyScale, profile.openDelay)
        (next.sleepDelay, next.filtersIdleReports) = (global.sleepDelay, global.filtersDeviceEvents)
        return next
    }
}

extension KeyboardRemapper.Device.Options {
    public init(_ device: MappingDocument.Device) {
        self.init(
            enabled: !device.ignored, managesLight: device.mirrorsCapsLock, swapsISO: device.swapsISOKeys, ignoresVendorEvents: device.ignoresVendorEvents, treatsAsBuiltIn: device.builtIn,
            disablesBuiltIn: device.disablesBuiltIn, motion: .init(device), sticks: .init(device))
    }
}

extension KeyboardRemapper.MotionTransform {
    public init(_ device: MappingDocument.Device) {
        self.init(swapping: device.swapped, flipping: device.flipped, discarding: device.discarded, movementScale: device.motionScale, wheelScale: device.wheelScale)
    }

    public init(
        swapping swapped: Set<MappingDocument.Device.Pair> = [], flipping flipped: Set<MappingDocument.Device.Axis> = [], discarding discarded: Set<MappingDocument.Device.Axis> = [],
        movementScale: Double = 1, wheelScale: Double = 1
    ) {
        func axes(_ pair: MappingDocument.Device.Pair, _ horizontal: MappingDocument.Device.Axis, _ vertical: MappingDocument.Device.Axis, scale: Double) -> PointerAxes {
            PointerAxes(
                scale: [flipped.contains(horizontal) ? -scale : scale, flipped.contains(vertical) ? -scale : scale], isSwapped: swapped.contains(pair),
                discarded: .init(horizontal: discarded.contains(horizontal), vertical: discarded.contains(vertical)))
        }
        let wheelDirection = swapped.contains(.wheels) ? -wheelScale : wheelScale
        self.init(movement: axes(.xy, .x, .y, scale: movementScale), wheel: axes(.wheels, .horizontal, .vertical, scale: wheelDirection))
    }
}

extension KeyboardRemapper.StickMotion {
    public init(_ device: MappingDocument.Device) {
        let formulas = device.formulas.map { axis, formula in (Formula(axis), formula) }
        self.init(isSwapped: device.swapsSticks, movement: .init(device.movement, gain: .movement), wheels: .init(device.wheels, gain: .wheels), formulas: Dictionary(uniqueKeysWithValues: formulas))
    }
}

extension KeyboardRemapper.StickMotion.Stick {
    fileprivate init(_ stick: MappingDocument.Device.Stick, gain: KeyboardRemapper.StickMotion.Gain) {
        self.init(deadZone: stick.deadZone, deltaThreshold: stick.deltaThreshold, continuedThreshold: stick.continuedThreshold, interval: stick.interval, gain: gain)
    }
}

extension KeyboardRemapper.StickMotion.Formula {
    fileprivate init(_ axis: MappingDocument.Device.Axis) {
        self =
            switch axis {
            case .x: .x
            case .y: .y
            case .horizontal: .horizontalWheel
            case .vertical: .verticalWheel
            }
    }
}
