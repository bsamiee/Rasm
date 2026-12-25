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

    public init(
        observingSystem: Bool = true, thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState, isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    ) {
        self.thermalState = thermalState
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        observers =
            observingSystem
            ? [
                NotificationCenter.default.addObserver(for: ProcessInfo.PowerStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() },
                NotificationCenter.default.addObserver(for: ProcessInfo.ThermalStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() }
            ] : []
    }

    isolated deinit { observers = [] }

    public func load(prefersReducedUsage: Bool = false) -> Load {
        switch (thermalState, isLowPowerModeEnabled || prefersReducedUsage) {
        case (.critical, _): .critical
        case (.serious, _): .hot
        case (.fair, _), (_, true): .saving
        case (.nominal, false): .nominal
        @unknown default: .saving
        }
    }

    private func refresh() { (thermalState, isLowPowerModeEnabled) = (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var powerMonitor: PowerMonitor? }
