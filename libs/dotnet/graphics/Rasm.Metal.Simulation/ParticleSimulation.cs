using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class ParticleSimulation : SimulationSolver {
    private readonly SimulationDomain _domain;

    private ParticleSimulation(MetalRenderer renderer, SimulationLibrary library, nint particles, SimulationDomain domain)
        : base(renderer, library, particles, static address => NativeMethods.simulation_particles_destroy((simulation_particles*)address)) => _domain = domain;

    public Option<IMTLBuffer> Particles => Shared<IMTLBuffer>(static particles => (nint)NativeMethods.simulation_particles_buffer_read((simulation_particles*)particles));

    public Option<IMTLBuffer> Alive => Shared<IMTLBuffer>(static particles => (nint)NativeMethods.simulation_particles_alive_read((simulation_particles*)particles));

    public uint Count => Read(static particles => NativeMethods.simulation_particles_count_read((simulation_particles*)particles));

    internal static IO<ParticleSimulation> Of(MetalRenderer renderer, SimulationLibrary library, SimulationDomain domain, uint capacity)
        => library.Made<simulation_particles, ParticleSimulation>(nameof(ParticleSimulation),
            (native, particles, error) => NativeMethods.simulation_particles_create(native, capacity, particles, error), particles => new ParticleSimulation(renderer, library, particles, domain));

    public IO<Unit> Advance(particle_step step, FluidSource source, float births, Option<(FluidSimulation Flow, SimulationFrame Frame)> air = default)
        => source.Bound(Renderer, _domain.Origin, FluidMedium.Air).Bind(born => IO.lift(() => Read(particles => Read(air.Map(static carrier => carrier.Flow), fluid => At(air, frame => SimulationLibrary.Called(error => {
            particle_step stated = step with { domain = _domain.Record };
            simulation_fluid_source given = born.Record;
            scheduling_status status = NativeMethods.simulation_particles_advance((simulation_particles*)particles, &stated, &given, births, (simulation_fluid*)fluid, (simulation_frame*)frame, Pace, error);
            GC.KeepAlive(born);
            return status;
        }, nameof(ParticleSimulation)))))));

    private static T At<T>(Option<(FluidSimulation Flow, SimulationFrame Frame)> air, Func<nint, T> read) => air.Match(Some: carrier => carrier.Frame.Read(read), None: () => read(0));
}
