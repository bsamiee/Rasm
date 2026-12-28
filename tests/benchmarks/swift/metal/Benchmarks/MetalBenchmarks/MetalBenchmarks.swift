internal import Benchmark

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    [
        Workload.filters, Workload.camera, Workload.color, Workload.film, Workload.painting, Workload.warping, Workload.transitions, Workload.layers, Workload.backgrounds, Workload.interface, Workload.air,
        Workload.water, Workload.ground, Workload.simulation, Workload.particles, Workload.charts, Workload.vector, Workload.models, Workload.surfaces
    ].joined().forEach { workload in workload.register() }
    registerDrawing()
    registerLuminance()
    registerCompilation()
}
