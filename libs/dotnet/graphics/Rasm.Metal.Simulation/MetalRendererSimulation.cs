using System.ComponentModel;
using Rasm.Imaging.Shading;

namespace Rasm.Metal.Simulation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRendererSimulation {
    extension(MetalRenderer renderer) {
        // --- [SOLVERS]

        [Description("Smoke, fire, wind or ink in water")]
        public IO<FluidSimulation> Fluid(
            SimulationDomain domain, FluidResolution resolution, FluidScene scene, Option<SimulationClock> clock = default, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => FluidSimulation.Of(renderer, library, domain, resolution, scene, clock.IfNone(SimulationClock.Film)));

        [Description("Waves over water, a drum or air, in a sheet or a volume")]
        public IO<WaveSimulation> Waves(SimulationDomain domain, UnitsNet.Length cell, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => WaveSimulation.Of(renderer, library, domain, cell));

        [Description("Open sea under a wind, whose waves are drawn on a grid of this many texels a side for each band")]
        public IO<OceanSimulation> Ocean(OceanSea sea, uint side = 256u, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => OceanSimulation.Of(renderer, library, sea, side));

        [Description("Sparks, dust, rain or snow, at most this many at a time")]
        public IO<ParticleSimulation> Particles(SimulationDomain domain, uint capacity, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => ParticleSimulation.Of(renderer, library, domain, capacity));

        // --- [PICTURES]

        public IO<Unit> Solve(GradientPicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Solved(picture));

        public IO<Unit> Draw(SimulationPicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Drawn(picture));

        public IO<Unit> Draw(AtmospherePicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Drawn(picture));

        public IO<Unit> Draw(FogPicture picture, Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(library => library.Drawn(picture));

        // --- [USAGE]

        [Description("Longest command, total GPU time and most memory of every solver opened with these settings")]
        public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> SimulationUsage(Option<SimulationSettings> settings = default)
            => SimulationLibrary.Of(renderer, settings).Bind(static library => IO.lift(() => library.Usage))
                .Map(static usage => (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
    }
}
