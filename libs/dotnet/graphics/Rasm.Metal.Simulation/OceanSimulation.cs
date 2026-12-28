using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record OceanSea {
    [Description("Side in meters of the square each band of waves repeats over, from ripples to swell")]
    public Vector3 Bands { get; init; } = new(7f, 53f, 397f);

    [Description("Wind 10 m above the water in meters a second")]
    public Vector2 Wind { get; init; } = new(8f, 0f);

    [Description("Distance over which the wind has blown")]
    public UnitsNet.Length Fetch { get; init; } = UnitsNet.Length.FromKilometers(100);

    public UnitsNet.Length Depth { get; init; } = UnitsNet.Length.FromMeters(200);

    [Description("Least wind the waves answer to")]
    public Speed LeastWind { get; init; } = Speed.FromMetersPerSecond(0.5);

    [Description("How much a young sea gathers at its main wavelength")]
    [Range(1d, 20d)] public float PeakEnhancement { get; init; } = 3.3f;

    [Description("How closely waves keep to the wind. 0 sends them everywhere")]
    [Range(0d, 1000d)] public float Narrowness { get; init; } = 8f;

    [Description("Share of the waves that runs in every direction")]
    [Range(0d, 1d)] public float EveryWay { get; init; } = 0.1f;

    public uint Seed { get; init; }

    internal ocean_sea Record
        => new() {
            sizes = Bands, wind = Wind, fetch = (float)Fetch.Meters, depth = (float)Depth.Meters, minimum_wind_speed = (float)LeastWind.MetersPerSecond,
            peak_enhancement = PeakEnhancement, directional_spread = Narrowness, isotropic_share = EveryWay, seed = Seed,
        };
}

[Description("White water left where crests break")]
public sealed record OceanFoam {
    [Description("Squeeze of the surface at which foam starts and is full. 1 is rest and 0 a fold")]
    public Vector2 Breaking { get; init; } = new(0.6f, 0.2f);

    [Description("Travel of the foam over the water in meters a second")]
    public Vector2 Drift { get; init; }

    [Description("Time in which half the foam is gone. Zero keeps it on breaking crests alone")]
    public NodaTime.Duration HalfLife { get; init; } = NodaTime.Duration.FromSeconds(4);

    internal simulation_foam Record => new() { breaking = Breaking, drift = Drift, half_life = (float)HalfLife.TotalSeconds };
}

public sealed unsafe class OceanSimulation : SimulationSolver {
    private OceanSimulation(MetalRenderer renderer, SimulationLibrary library, nint ocean)
        : base(renderer, library, ocean, static address => NativeMethods.simulation_ocean_destroy((simulation_ocean*)address)) { }

    [Description("Displacement and slope of each band, as layers of one texture")]
    public Option<IMTLTexture> Waves => Shared<IMTLTexture>(static ocean => (nint)NativeMethods.simulation_ocean_waves_read((simulation_ocean*)ocean));

    [Description("Strength of every wave. The first texel holds the variance of the slopes")]
    public Option<IMTLTexture> Spectrum => Shared<IMTLTexture>(static ocean => (nint)NativeMethods.simulation_ocean_spectrum_read((simulation_ocean*)ocean));

    [Description("Foam of each band, absent after an advance without it")]
    public Option<IMTLTexture> Foam => Shared<IMTLTexture>(static ocean => (nint)NativeMethods.simulation_ocean_foam_read((simulation_ocean*)ocean));

    internal static IO<OceanSimulation> Of(MetalRenderer renderer, SimulationLibrary library, OceanSea sea, uint side)
        => library.Made<simulation_ocean, OceanSimulation>(nameof(OceanSimulation), (native, ocean, error) => {
            ocean_sea stated = sea.Record;
            return NativeMethods.simulation_ocean_create(native, &stated, side, ocean, error);
        }, ocean => new OceanSimulation(renderer, library, ocean));

    [Description("Choppiness is how far water moves toward the crests, which sharpens them, from 0 to 2")]
    public IO<Unit> Advance(NodaTime.Duration time, float choppiness = 1f, Option<OceanFoam> foam = default)
        => IO.lift(() => Read(ocean => SimulationLibrary.Called(error => {
            simulation_foam stated = foam.Map(static held => held.Record).IfNone(default(simulation_foam));
            return NativeMethods.simulation_ocean_advance((simulation_ocean*)ocean, time.TotalSeconds, choppiness, foam.IsSome ? &stated : null, Pace, error);
        }, time)));
}
