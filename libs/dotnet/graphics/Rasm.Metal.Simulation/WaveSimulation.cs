using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class WaveSimulation : SolverState {
    private WaveSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    public static IO<WaveSimulation> Create(SimulationLibrary library, simulation_domain domain, float cellMeters)
        => IO.lift(() => {
            simulation_waves* made = null;
            simulation_waves** created = &made;
            lock (library.Gate)
                return SimulationLibrary.Called(error => {
                    simulation_domain box = domain;
                    return NativeMethods.simulation_waves_create(library.Native, &box, cellMeters, created, error);
                }, domain).Map(_ => new WaveSimulation(library, (nint)(*created)));
        });

    private protected override void Destroy(nint state) => NativeMethods.simulation_waves_destroy((simulation_waves*)state);

    public IO<Unit> Advance(wave_step step, Option<IMTLTexture> forcing = default, Option<IMTLTexture> depth = default, Seq<FluidObstacle> obstacles = default)
        => IO.lift(() => Read(state => {
            ReadOnlySpan<fluid_obstacle> bound = obstacles.Map(static obstacle => obstacle.Bound).ToArray();
            fixed (fluid_obstacle* first = bound) {
                fluid_obstacle* standing = first;
                nuint count = (nuint)bound.Length;
                Fin<Unit> called = SimulationLibrary.Called(error => {
                    wave_step stated = step;
                    return NativeMethods.simulation_waves_advance(
                        (simulation_waves*)state, &stated, SimulationLibrary.Pointer(forcing), SimulationLibrary.Pointer(depth), standing, count, error);
                }, step);
                GC.KeepAlive((forcing, depth, obstacles));
                return called;
            }
        }));

    public Option<IMTLTexture> Surface => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_waves_surface_read((simulation_waves*)state));

    public Option<IMTLTexture> State => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_waves_state_read((simulation_waves*)state));
}
