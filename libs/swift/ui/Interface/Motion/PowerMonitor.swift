public import Foundation
public import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class PowerMonitor {
    public enum Load: Comparable, Hashable, Sendable {
        case nominal
        case saving
        case hot
        case critical
    }

    public static let shared = PowerMonitor()

    public private(set) var thermalState: ProcessInfo.ThermalState
    public private(set) var isLowPowerModeEnabled: Bool

    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []

    public init(thermalState: ProcessInfo.ThermalState, isLowPowerModeEnabled: Bool) { (self.thermalState, self.isLowPowerModeEnabled) = (thermalState, isLowPowerModeEnabled) }

    public convenience init() {
        self.init(
            reading: { (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled) },
            observing: { refresh in
                [
                    NotificationCenter.default.addObserver(for: ProcessInfo.PowerStateDidChangeMessage.self) { _ in await refresh() },
                    NotificationCenter.default.addObserver(for: ProcessInfo.ThermalStateDidChangeMessage.self) { _ in await refresh() }
                ]
            })
    }

    init(
        reading read: @escaping @MainActor () -> (thermalState: ProcessInfo.ThermalState, isLowPowerModeEnabled: Bool),
        observing register: (@escaping @MainActor () -> Void) -> [NotificationCenter.ObservationToken]
    ) {
        (thermalState, isLowPowerModeEnabled) = read()
        let refresh: @MainActor () -> Void = { [weak self] in
            let latest = read()
            self?.thermalState = latest.thermalState
            self?.isLowPowerModeEnabled = latest.isLowPowerModeEnabled
        }
        observers = register(refresh)
        refresh()
    }

    public func load(prefersReducedUsage: Bool = false) -> Load {
        switch (thermalState, isLowPowerModeEnabled || prefersReducedUsage) {
        case (.critical, _): .critical
        case (.serious, _): .hot
        case (.fair, _), (_, true): .saving
        case (.nominal, false): .nominal
        @unknown default: .saving
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var powerMonitor: PowerMonitor? }
