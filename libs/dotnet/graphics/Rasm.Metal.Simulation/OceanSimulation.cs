using Metal;
using NodaTime;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class OceanSimulation : SolverState {
    private OceanSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    public static IO<OceanSimulation> Create(SimulationLibrary library, ocean_sea sea, uint side)
        => IO.lift(() => {
            simulation_ocean* made = null;
            simulation_ocean** created = &made;
            lock (library.Gate)
                return SimulationLibrary.Called(error => {
                    ocean_sea stated = sea;
                    return NativeMethods.simulation_ocean_create(library.Native, &stated, side, created, error);
                }, sea).Map(_ => new OceanSimulation(library, (nint)(*created)));
        });

    private protected override void Destroy(nint state) => NativeMethods.simulation_ocean_destroy((simulation_ocean*)state);

    public IO<Unit> Advance(Duration time, float choppiness, Option<simulation_foam> foam = default)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error => {
            simulation_foam stated = foam.IfNone(default(simulation_foam));
            return NativeMethods.simulation_ocean_advance((simulation_ocean*)state, time.TotalSeconds, choppiness, foam.IsSome ? &stated : null, error);
        }, time)));

    public Option<IMTLTexture> Waves => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_ocean_waves_read((simulation_ocean*)state));

    public Option<IMTLTexture> Spectrum => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_ocean_spectrum_read((simulation_ocean*)state));

    public Option<IMTLTexture> Foam => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_ocean_foam_read((simulation_ocean*)state));
}
