using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class ParticleSimulation : SolverState {
    private ParticleSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    public static IO<ParticleSimulation> Create(SimulationLibrary library, uint capacity)
        => IO.lift(() => {
            simulation_particles* made = null;
            simulation_particles** created = &made;
            lock (library.Gate)
                return SimulationLibrary.Called(error => NativeMethods.simulation_particles_create(library.Native, capacity, created, error), capacity)
                    .Map(_ => new ParticleSimulation(library, (nint)(*created)));
        });

    private protected override void Destroy(nint state) => NativeMethods.simulation_particles_destroy((simulation_particles*)state);

    public IO<Unit> Advance(particle_step step, FluidSource source, float births, Option<FluidSimulation> air = default)
        => IO.lift(() => Read(state => {
            fluid_source bound = source.Bound;
            fluid_source* feeding = &bound;
            Fin<Unit> called = SimulationLibrary.Called(error => {
                particle_step stated = step;
                return NativeMethods.simulation_particles_advance(
                    (simulation_particles*)state, &stated, feeding, births, (simulation_fluid*)air.Map(static fluid => fluid.DangerousGetHandle()).IfNone(0), error);
            }, step);
            GC.KeepAlive((source, air));
            return called;
        }));

    public Option<IMTLBuffer> Particles => Shared<IMTLBuffer>(static state => (nint)NativeMethods.simulation_particles_buffer_read((simulation_particles*)state));

    public Option<IMTLBuffer> Alive => Shared<IMTLBuffer>(static state => (nint)NativeMethods.simulation_particles_alive_read((simulation_particles*)state));

    public uint Count => Read(static state => NativeMethods.simulation_particles_count_read((simulation_particles*)state));
}
