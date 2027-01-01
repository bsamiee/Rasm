internal import AppKit
internal import Concurrency
internal import Desktop
internal import Encoding
internal import Foundation
internal import Host
internal import Interface
internal import Observation
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class RingLevels {
    private enum Device {
        case output(AudioOutput)
        case light(Backlight)

        init(_ target: ActionValue.Level, screen: NSScreen?) throws(ActionError) {
            do {
                self =
                    switch target {
                    case .volume: .output(try ActionError.require(AudioOutput.current, or: .level(target)))
                    case .brightness: .light(.display(screen?.displayID ?? .main))
                    case .keyboard: .light(try ActionError.require(Backlight.keyboards.first, or: .level(target)))
                    }
            } catch let error as ActionError { throw error } catch { throw .failed(.ring, error) }
        }

        var percent: Double? {
            let level =
                switch self {
                case .output(let output): output.volume
                case .light(let light): light.level
                }
            return level.map { ActionValue.Level.scale.value(at: Double($0)) }
        }
    }

    private(set) var values: [ActionValue.Level: Double] = [:]
    @ObservationIgnored private var editors: [ActionValue.Level: EditSession<Double>] = [:]
    private let updates = Broadcast<(target: ActionValue.Level, percent: Double)>()
    private let edits: Task<Bool, Never>

    static func read(_ level: ActionValue.Level) throws(ActionError) -> Double? { try Device(level, screen: NSScreen.main).percent }

    static func set(_ value: Double, on level: ActionValue.Level) async throws(any Error) {
        let fraction = Float(ActionValue.Level.scale.fraction(of: value))
        switch try Device(level, screen: NSScreen.main) {
        case .output(let output): _ = try await output.apply(.level(fraction))
        case .light(let light): try light.setLevel(fraction)
        }
    }

    init(_ levels: Set<ActionValue.Level>, screen: NSScreen?, in session: Session, cancel: @escaping @MainActor () -> Void) {
        let devices: [ActionValue.Level: Device] = Dictionary(
            uniqueKeysWithValues: levels.compactMap { level -> (ActionValue.Level, Device)? in
                do throws(ActionError) { return (level, try Device(level, screen: screen)) } catch .level { return nil } catch {
                    session.report(error)
                    return nil
                }
            })
        let original = devices.compactMapValues(\Device.percent)
        let stream = updates.stream(bufferingNewest: devices.count, coalescingBy: { $0.target })
        edits = Task { [weak session] in
            var output: AudioOutput.Edit?
            var lights: [Backlight: Float] = [:]
            do {
                try await stream.forEach { change async throws(any Error) in
                    try HostError.checkCancellation()
                    let (level, percent) = change.element
                    let fraction = Float(ActionValue.Level.scale.fraction(of: percent))
                    switch devices[level] {
                    case .output(let device):
                        output =
                            switch output {
                            case let active?: active
                            case nil: try await device.beginEdit()
                            }
                        try HostError.checkCancellation()
                        _ = try await output?.apply(.level(fraction))
                    case .light(let light):
                        let start = try ActionError.require(original[level], or: .level(level))
                        try light.setLevel(fraction)
                        lights[light] = Float(ActionValue.Level.scale.fraction(of: start))
                    case nil: throw ActionError.level(level)
                    }
                }
                try HostError.checkCancellation()
                try await output?.commit()
                return true
            } catch {
                switch error {
                case HostError.cancelled where Task.isCancelled: break
                default:
                    cancel()
                    session?.report(error)
                }
            }
            do { try await output?.restore() } catch { session?.report(error) }
            lights.forEach { light, start in do { try light.setLevel(start) } catch { session?.report(error) } }
            return false
        }
        values = original
        editors = original.mapKeyedValues { level, initial in
            let source = Binding<Double>(
                get: { [weak self] in self?.values[level] ?? initial },
                set: { [weak self] value in
                    self?.values[level] = value
                    self?.updates.yield((level, value))
                })
            return EditSession(source)
        }
    }

    func end(reverting: Bool) -> Task<Bool, Never> {
        (reverting ? edits : nil)?.cancel()
        updates.finish()
        editors.removeAll()
        return edits
    }

    func editor(for value: Ring.Value) -> (target: ActionValue.Level, value: EditSession<Double>, axis: AdjustableAxis)? {
        editors[value.target].map { (value.target, $0, AdjustableAxis("\(value.target.title)", on: value.scale, unit: Text("%"))) }
    }
}
