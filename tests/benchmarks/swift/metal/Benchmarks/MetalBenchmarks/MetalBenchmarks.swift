internal import Benchmark
internal import BenchmarkSupport

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    PipelineSuite.register()
    CoreEffectsSuite.register()
    FinishingSuite.register()
    MaterialsSuite.register()
    SimulationSuite.register()
    TransitionsSuite.register()
    ViewportSuite.register()
    ModelSuite.register()
    VisualizationSuite.register()
}
