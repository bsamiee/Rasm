internal import Benchmark
internal import BenchmarkSupport

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    registerBackgrounds()
    registerCamera()
    registerCharts()
    registerColor()
    registerDepth()
    registerFilm()
    registerFilters()
    registerGround()
    registerInterface()
    registerLayers()
    registerModels()
    registerPainting()
    registerParticles()
    registerPipelines()
    registerPrint()
    registerSimulation()
    registerSky()
    registerTransitions()
    registerVector()
    registerVideo()
    registerViewport()
    registerWarping()
    registerWater()
}
