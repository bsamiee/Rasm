using System.ComponentModel;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRendererSimulation {
    extension(MetalRenderer renderer) {
        // --- [SOLVERS]

        [Description("A set of solvers with one clock. It and they go on when this renderer closes")]
        public IO<SimulationWorld> World(Option<SimulationClock> clock = default, Option<SimulationSettings> settings = default)
            => SimulationWorld.Of(renderer, clock.IfNone(SimulationClock.Film), settings);

        // --- [PICTURES]

        public IO<Unit> Solve(GradientPicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Solved(picture));

        // --- [USAGE]

        [Description("Longest command, total GPU time and most memory of every solver opened with these settings")]
        public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> SimulationUsage(Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(static library => IO.lift(() => library.Usage))
                .Map(static usage => (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
    }
}
