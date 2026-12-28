using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Waves of another wind that arrive from far away")]
public sealed record OceanSwell(
    [property: Description("Mean height of the highest third of its waves")] UnitsNet.Length Height,
    [property: Description("Time between its crests")] NodaTime.Duration Period) {
    [Description("Way it runs, from the first axis of the water toward the second")]
    public Angle Heading { get; init; }

    [Description("Deviation of its directions")]
    public Angle Spread { get; init; } = Angle.FromDegrees(10);

    [Description("Deviation of its periods over their mean. Little of it gives long even sets")]
    [Range(0.01d, 1d)] public float Irregularity { get; init; } = 0.08f;

    internal simulation_ocean_swell Record
        => new() {
            height = (float)Height.Meters, period = (float)Period.TotalSeconds, heading = (float)Heading.Radians, spread = (float)Spread.Radians, irregularity = Irregularity,
        };
}

[Description("Height of the waves of one length over what the sea gives them")]
public sealed record OceanGain(UnitsNet.Length Wavelength, [property: Range(0d, 16d)] float Factor);

public sealed record OceanSea {
    [Description("Mean wind 10 m above the water in meters a second, along the two axes of the water")]
    public Vector2 Wind { get; init; } = new(8f, 0f);

    [Description("Distance over which the wind has blown. Waves stop growing once they run as fast as the wind")]
    public UnitsNet.Length Fetch { get; init; } = UnitsNet.Length.FromKilometers(100);

    public UnitsNet.Length Depth { get; init; } = UnitsNet.Length.FromMeters(200);

    [Description("How much a young sea gathers at its main wavelength")]
    [Range(1d, 20d)] public float PeakEnhancement { get; init; } = 3.3f;

    [Description("How closely waves keep to the wind, 1 as measured and 0 for every direction alike")]
    [Range(0d, 10d)] public float Narrowness { get; init; } = 1f;

    [Description("Share left of the waves that run against the wind, 1 as measured")]
    [Range(0d, 1d)] public float Opposing { get; init; } = 1f;

    [Description("Surface tension, which speeds ripples up")]
    public ForcePerLength Tension { get; init; } = ForcePerLength.FromNewtonsPerMeter(0.073);

    [Description("How far water moves toward the crests, which sharpens them, 1 as in real waves")]
    [Range(0d, 2d)] public float Choppiness { get; init; } = 1f;

    [Description("Finest wave formed as relief. Finer ones widen the glitter")]
    public UnitsNet.Length Shortest { get; init; } = UnitsNet.Length.FromCentimeters(50);

    [Description("Time after which the sea starts again. Omit for a sea that never does")]
    public Option<NodaTime.Duration> Repeat { get; init; }

    [Description("Swells of other winds, at most 4")]
    public Seq<OceanSwell> Swells { get; init; }

    [Description("Gains by wavelength, at most 8, blended between them and level past the ends. Omit to leave the sea as the wind raises it")]
    public Seq<OceanGain> Gains { get; init; }

    [Description("Draw of the waves. One draw grows and turns with the wind")]
    public uint Seed { get; init; }

    internal simulation_ocean_sea Record
        => new() {
            wind = new shading_weather_wind { velocity = new Vector3(Wind.X, 0f, Wind.Y) }, fetch = (float)Fetch.Meters, depth = (float)Depth.Meters,
            peak_enhancement = PeakEnhancement, narrowness = Narrowness, opposing = Opposing, tension = (float)Tension.NewtonsPerMeter, choppiness = Choppiness,
            shortest = (float)Shortest.Meters, repeat = Repeat.Map(static time => (float)time.TotalSeconds).IfNone(0f), seed = Seed,
            swell_count = (uint)Swells.Count, gain_count = (uint)Gains.Count,
            swells = Swells.Take((int)NativeMethods.simulation_ocean_most_swells).Map(static swell => swell.Record).ToArray(),
            gains = toSeq(Gains.OrderBy(static gain => gain.Wavelength)).Take((int)NativeMethods.simulation_ocean_most_gains)
                .Map(static gain => new simulation_ocean_gain { wavelength = (float)gain.Wavelength.Meters, factor = gain.Factor }).ToArray(),
        };
}

[Description("The sea of one frame, in square tiles that repeat, one for each band of waves. Its textures are whole for as long as the frame is held")]
public sealed record SolvedOcean(
    [property: Description("Two layers for each band: displacement in meters and shear, then slope and stretch along both axes")] IMTLTexture Waves,
    [property: Description("A layer for each band: velocity of the surface in meters a second, then its upward acceleration")] IMTLTexture Motion,
    [property: Description("Side and slopes of each tile, longest waves first, and the slopes of ripples too short for them")] effect_water_bands Bands,
    SimulationFrame Frame);

public sealed unsafe class OceanSimulation : SimulationSolver {
    private OceanSimulation(MetalRenderer renderer, SimulationLibrary library, nint ocean)
        : base(renderer, library, ocean, static address => NativeMethods.simulation_ocean_destroy((simulation_ocean*)address)) { }

    internal static IO<OceanSimulation> Of(SimulationWorld world, SimulationLibrary library, OceanSea sea, uint side)
        => world.Made<simulation_ocean, OceanSimulation>(nameof(OceanSimulation), (native, ocean, error) => {
            simulation_ocean_sea stated = sea.Record;
            return NativeMethods.simulation_ocean_create(native, &stated, side, ocean, error);
        }, (renderer, ocean) => new OceanSimulation(renderer, library, ocean));

    [Description("Holds from the next frame the world solves, and can change how many bands the sea has")]
    public IO<Unit> Edit(OceanSea sea)
        => IO.lift(() => Read(ocean => SimulationLibrary.Called(error => {
            simulation_ocean_sea stated = sea.Record;
            return NativeMethods.simulation_ocean_edit((simulation_ocean*)ocean, &stated, error);
        }, nameof(OceanSimulation))));

    public IO<SolvedOcean> Solved(SimulationFrame frame)
        => IO.lift(() => frame.Read(instant => Read(ocean => {
            simulation_ocean_planes found = default;
            simulation_ocean_planes* planes = &found;
            return SimulationLibrary.Called(error => NativeMethods.simulation_ocean_planes_read((simulation_ocean*)ocean, (simulation_frame*)instant, planes, error), nameof(OceanSimulation))
                .Bind(_ => from waves in Plane(planes->waves)
                           from motion in Plane(planes->motion)
                           select new SolvedOcean(waves, motion, planes->bands, frame));
        })));

    private static Fin<IMTLTexture> Plane(void* texture)
        => Optional(Runtime.GetINativeObject<IMTLTexture>((nint)texture, owns: false)).ToFin(Fault.Of(MetalReason.Missing, nameof(OceanSimulation)));
}
