
namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRendererSimulation {
    extension(MetalRenderer renderer) {
        public IO<SimulationWorld> World(Option<NodaTime.Duration> interval = default, ulong history = 1UL << 30, PipelineFiles? pipelines = null, Seq<string> shaderLibraries = default)
            => SimulationWorld.Of(renderer, interval.IfNone(static () => NodaTime.Duration.FromSeconds(1d / 24d)), history, pipelines ?? new PipelineFiles(), shaderLibraries);
    }
}
