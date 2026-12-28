using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class OceanSimulation : SolverState {
    private OceanSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    protected override void Destroy(nint value) => NativeMethods.simulation_ocean_destroy((simulation_ocean*)value);

    public Option<IMTLTexture> Waves => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_ocean_waves_read((simulation_ocean*)state));

    public Option<IMTLTexture> Spectrum => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_ocean_spectrum_read((simulation_ocean*)state));

    public Option<IMTLTexture> Foam => Shared<IMTLTexture>(static state => (nint)NativeMethods.simulation_ocean_foam_read((simulation_ocean*)state));

    public static IO<OceanSimulation> Create(SimulationLibrary library, ocean_sea sea, uint side)
        => library.Create<simulation_ocean, OceanSimulation>(sea, (native, result, error) => {
            ocean_sea stated = sea;
            return NativeMethods.simulation_ocean_create(native, &stated, side, result, error);
        }, static (owner, handle) => new(owner, handle));

    public IO<Unit> Advance(NodaTime.Duration time, float choppiness, Option<simulation_foam> foam = default)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error => {
            simulation_foam stated = foam.IfNone(default(simulation_foam));
            return NativeMethods.simulation_ocean_advance((simulation_ocean*)state, time.TotalSeconds, choppiness, foam.IsSome ? &stated : null, Pace, error);
        }, time)));
}
