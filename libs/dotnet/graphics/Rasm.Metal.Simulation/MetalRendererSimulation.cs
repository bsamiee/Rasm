using System.ComponentModel;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRendererSimulation {
    extension(MetalRenderer renderer) {
        [Description("A set of solvers with one clock and the pace of this renderer, which go on when it closes. The interval leads from one state to the next, 24 to a second without one. "
            + "The history is the bytes kept for earlier states, and 0 keeps the present and the one before it, for a world that only runs forward. "
            + "Shader libraries are searched beside the solvers' own")]
        public IO<SimulationWorld> World(Option<NodaTime.Duration> interval = default, ulong history = 1UL << 30, PipelineFiles? pipelines = null, Seq<string> shaderLibraries = default)
            => SimulationWorld.Of(renderer, interval.IfNone(static () => NodaTime.Duration.FromSeconds(1d / 24d)), history, pipelines ?? new PipelineFiles(), shaderLibraries);
    }
}
