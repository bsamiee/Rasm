using System.ComponentModel;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRendererSimulation {
    extension(MetalRenderer renderer) {
        // --- [SOLVERS]

        [Description("A set of solvers with one clock. It and they go on when this renderer closes")]
        public IO<SimulationWorld> World(Option<SimulationClock> clock = default, Option<SimulationSettings> settings = default)
            => SimulationWorld.Of(renderer, clock.IfNone(SimulationClock.Film), settings);

        [Description("Open sea under a wind, whose waves are drawn on a grid of this many texels a side for each band")]
        public IO<OceanSimulation> Ocean(OceanSea sea, uint side = 256u, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Owned(renderer, settings, (own, library) => OceanSimulation.Of(own, library, sea, side));

        [Description("Sparks, dust, rain or snow, at most this many at a time")]
        public IO<ParticleSimulation> Particles(SimulationDomain domain, uint capacity, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Owned(renderer, settings, (own, library) => ParticleSimulation.Of(own, library, domain, capacity));

        // --- [PICTURES]

        public IO<Unit> Solve(GradientPicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Solved(picture));

        [Description("Grains over a picture and inside the smoke around them")]
        public IO<Unit> Draw(GrainPicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Drawn(picture));

        public IO<Unit> Draw(AtmospherePicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Drawn(picture));

        // --- [USAGE]

        [Description("Longest command, total GPU time and most memory of every solver opened with these settings")]
        public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> SimulationUsage(Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(static library => IO.lift(() => library.Usage))
                .Map(static usage => (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
    }
}
