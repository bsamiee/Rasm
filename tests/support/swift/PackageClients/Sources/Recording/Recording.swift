internal import Effects
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SimulationLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

public func record(from input: URL, to output: URL, using image: URL, on queue: any MTL4CommandQueue) throws(RenderingError) -> Field? {
    let snapshot = try Fluid.Snapshot.open(input, on: queue, library: image)
    let temperature = snapshot.field(.temperature)
    try snapshot.keep(at: output, on: queue, library: image)
    return temperature
}
