using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class WaveSimulation : SolverState {
    private WaveSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    protected override void Destroy(nint value) => NativeMethods.simulation_waves_destroy((simulation_waves*)value);

    public Option<IMTLTexture> Surface => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_waves_surface_read((simulation_waves*)state));

    public Option<IMTLTexture> State => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_waves_state_read((simulation_waves*)state));

    public static IO<WaveSimulation> Create(SimulationLibrary library, simulation_domain domain, float cellMeters)
        => library.Create<simulation_waves, WaveSimulation>(domain, (native, result, error) => {
            simulation_domain box = domain;
            return NativeMethods.simulation_waves_create(native, &box, cellMeters, result, error);
        }, static (owner, handle) => new(owner, handle));

    public IO<Unit> Advance(wave_step step, Option<IMTLTexture> forcing = default, Option<IMTLTexture> depth = default, Seq<FluidObstacle> obstacles = default)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error => {
            ReadOnlySpan<fluid_obstacle> bound = obstacles.Map(static obstacle => obstacle.Bound).AsSpan();
            fixed (fluid_obstacle* first = bound) {
                wave_step stated = step;
                return NativeMethods.simulation_waves_advance(
                    (simulation_waves*)state, &stated, SimulationLibrary.Pointer(forcing), SimulationLibrary.Pointer(depth), first, (nuint)bound.Length, Pace, error);
            }
        }, step)));
}
