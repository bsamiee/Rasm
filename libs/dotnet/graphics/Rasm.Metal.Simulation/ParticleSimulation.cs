using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class ParticleSimulation : SolverState {
    private ParticleSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    protected override void Destroy(nint value) => NativeMethods.simulation_particles_destroy((simulation_particles*)value);

    public Option<IMTLBuffer> Particles => Shared<IMTLBuffer>(static state => (nint)NativeMethods.simulation_particles_buffer_read((simulation_particles*)state));

    public Option<IMTLBuffer> Alive => Shared<IMTLBuffer>(static state => (nint)NativeMethods.simulation_particles_alive_read((simulation_particles*)state));

    public uint Count => Read(static state => NativeMethods.simulation_particles_count_read((simulation_particles*)state));

    public static IO<ParticleSimulation> Create(SimulationLibrary library, uint capacity)
        => library.Create<simulation_particles, ParticleSimulation>(capacity,
            (native, result, error) => NativeMethods.simulation_particles_create(native, capacity, result, error), static (owner, handle) => new(owner, handle));

    public IO<Unit> Advance(particle_step step, FluidSource source, float births, Option<FluidSimulation> air = default)
        => IO.lift(() => Read(state => Read(air, fluid => SimulationLibrary.Called(error => {
            particle_step stated = step;
            fluid_source bound = source.Bound;
            return NativeMethods.simulation_particles_advance((simulation_particles*)state, &stated, &bound, births, (simulation_fluid*)fluid, Pace, error);
        }, step))));
}
