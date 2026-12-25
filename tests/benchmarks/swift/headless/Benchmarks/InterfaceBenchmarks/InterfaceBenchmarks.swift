internal import Benchmark
internal import BenchmarkSupport
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let frameTimes: [TimeInterval] = (1...240).map { frame in Double(frame) / 120 }
private let targets: [Double] = frameTimes.map { time in 640 * sin(time * 2.4) + 180 * sin(time * 9.1) }
private let presets: [(label: String, dynamics: SecondOrderDynamics)] = [("snappy", .snappy), ("smooth", .smooth), ("bouncy", .bouncy)]

private func mixedOverlays(_ count: Int) -> [Overlay] {
    let presets: [Overlay] = [.dialog, .toast, .banner, .drawer, .palette]
    return (0..<count).map { index in Overlay(presets[index % presets.count]) { ($0.priority, $0.timeout) = (index % 4, .seconds(2)) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    let trajectory = ["frames": "\(frameTimes.count)"]
    presets.forEach { label, dynamics in
        Benchmark("SecondOrderDynamics.sample", configuration: .init(tags: trajectory.merging(["preset": label]) { _, stated in stated })) { _, system in
            blackHole(zip(frameTimes, targets).reduce(SecondOrderDynamics.State<Double>()) { state, frame in system.sample(target: frame.1, at: frame.0, from: state) })
        } setup: {
            dynamics
        }
    }
    [16, 256].forEach { overlays in
        Benchmark("OverlayController.present", configuration: .init(tags: ["overlays": "\(overlays)"])) { _, shown in
            await MainActor.run {
                let controller = OverlayController()
                shown.forEach { overlay in blackHole(controller.present(overlay) { EmptyView() }) }
                controller.dismissAll(animated: false)
            }
        } setup: {
            mixedOverlays(overlays)
        }
    }
}
