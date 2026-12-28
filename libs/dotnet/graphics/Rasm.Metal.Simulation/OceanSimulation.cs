using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The sea of one frame, in square tiles that repeat, one for each band of waves. Its textures are whole for as long as the frame is held")]
public sealed record SolvedOcean(
    [property: Description("Two layers for each band: displacement in meters and shear, then slope and stretch along both axes")] IMTLTexture Waves,
    [property: Description("A layer for each band: velocity of the surface in meters a second, then its upward acceleration")] IMTLTexture Motion,
    [property: Description("Side and slopes of each tile, longest waves first, and the slopes of ripples too short for them")] effect_water_bands Bands,
    SimulationFrame Frame) {
    [Description("The sea as water in a scene takes it, with foam and ripples of the same frame. Ripples come from a sheet of waves whose second axis is that of the water, and no height of theirs passes the highest. Hold the frame until the GPU has drawn it")]
    public SeaRelief Relief(Option<SolvedFoam> foam = default, Option<(SolvedVolume Heights, UnitsNet.Length Highest)> ripples = default)
        => new(Lent(Waves), Bands) {
            Foam = foam.Map(static held => (Lent(held.Ages), held.Window)),
            Ripples = ripples.Map(static held => (held.Heights.Volume, new effect_water_ripples {
                corner = held.Heights.Reading.place.origin.AsVector2(), size = held.Heights.Reading.extent.AsVector2(), highest = (float)held.Highest.Meters,
            })),
        };

    private static KernelVolume Lent(IMTLTexture texture) => new KernelVolume.Held(TextureLease.Lent(texture));
}

public sealed unsafe class OceanSimulation : SimulationSolver {
    private OceanSimulation(MetalRenderer renderer, SimulationLibrary library, nint ocean)
        : base(renderer, library, ocean, static address => NativeMethods.simulation_ocean_destroy((simulation_ocean*)address)) { }

    internal static IO<OceanSimulation> Of(SimulationWorld world, SimulationLibrary library, OceanSea sea, uint side)
        => world.Made<simulation_ocean, OceanSimulation>(nameof(OceanSimulation), (native, ocean, error) => {
            simulation_ocean_sea stated = sea.Parameters();
            return NativeMethods.simulation_ocean_create(native, &stated, side, ocean, error);
        }, (renderer, ocean) => new OceanSimulation(renderer, library, ocean));

    [Description("Holds from the next frame the world solves, and can change how many bands the sea has")]
    public IO<Unit> Edit(OceanSea sea)
        => IO.lift(() => Read(ocean => SimulationLibrary.Called(error => {
            simulation_ocean_sea stated = sea.Parameters();
            return NativeMethods.simulation_ocean_edit((simulation_ocean*)ocean, &stated, error);
        }, nameof(OceanSimulation))));

    public IO<SolvedOcean> Solved(SimulationFrame frame)
        => IO.lift(() => frame.Read(instant => Read(ocean => {
            simulation_ocean_planes found = default;
            simulation_ocean_planes* planes = &found;
            return SimulationLibrary.Called(error => NativeMethods.simulation_ocean_planes_read((simulation_ocean*)ocean, (simulation_frame*)instant, planes, error), nameof(OceanSimulation))
                .Bind(_ => from waves in Held((nint)planes->waves, nameof(OceanSimulation))
                           from motion in Held((nint)planes->motion, nameof(OceanSimulation))
                           select new SolvedOcean(waves, motion, planes->bands, frame));
        })));
}

// --- [FOAM]

[Description("White water left where crests break, kept on square rings around one middle, each twice as wide as the one inside it")]
public sealed record OceanFoam([property: Description("Side of the first ring. A sea that repeats over a tile keeps its foam on that tile")] UnitsNet.Length Size) {
    public static OceanFoam Whitecaps { get; } = new(UnitsNet.Length.FromMeters(120));

    [Description("Middle of the rings along the two axes of the water in meters, which can follow an eye")]
    public Vector2 Center { get; init; }

    [Range(1, 8)] public uint Rings { get; init; } = 4u;

    [Description("Squeeze of the surface at which foam starts and is full. 1 is a fold")]
    public Vector2 Breaking { get; init; } = new(0.35f, 0.9f);

    [Description("Travel of the foam over the water in meters a second")]
    public Vector2 Drift { get; init; } = new(0.15f, 0.05f);

    [Description("Time in which half of it is gone. Zero keeps it on breaking crests alone")]
    public NodaTime.Duration HalfLife { get; init; } = NodaTime.Duration.FromSeconds(4);

    internal simulation_foam Record
        => new() {
            window = new effect_water_window { center = Center, size = (float)Size.Meters, rings = Rings }, breaking = Breaking, drift = Drift, half_life = (float)HalfLife.TotalSeconds,
        };
}

[Description("Foam of one frame. Its texture is whole for as long as the frame is held")]
public sealed record SolvedFoam(
    [property: Description("Age of the foam on the water in whole numbers, a layer for each ring")] IMTLTexture Ages,
    [property: Description("Region the rings lie on")] effect_water_window Window,
    SimulationFrame Frame);

public sealed unsafe class FoamSimulation : SimulationSolver {
    private FoamSimulation(MetalRenderer renderer, SimulationLibrary library, nint foams)
        : base(renderer, library, foams, static address => NativeMethods.simulation_foams_destroy((simulation_foams*)address)) { }

    internal static IO<FoamSimulation> Of(SimulationWorld world, SimulationLibrary library, OceanSimulation sea, OceanFoam foam, uint side)
        => world.Made<simulation_foams, FoamSimulation>(nameof(FoamSimulation), (native, foams, error) => Stated(sea, foam, stated =>
            NativeMethods.simulation_foams_create(native, stated, side, foams, error)), (renderer, foams) => new FoamSimulation(renderer, library, foams));

    [Description("Holds from the next frame the world solves, over this sea or another of the same world")]
    public IO<Unit> Edit(OceanSimulation sea, OceanFoam foam)
        => IO.lift(() => Read(foams => SimulationLibrary.Called(error => Stated(sea, foam, stated =>
            NativeMethods.simulation_foams_edit((simulation_foams*)foams, stated, error)), nameof(FoamSimulation))));

    public IO<SolvedFoam> Solved(SimulationFrame frame)
        => IO.lift(() => frame.Read(instant => Read(foams => {
            simulation_foam_planes found = default;
            simulation_foam_planes* planes = &found;
            return SimulationLibrary.Called(error => NativeMethods.simulation_foams_planes_read((simulation_foams*)foams, (simulation_frame*)instant, planes, error), nameof(FoamSimulation))
                .Bind(_ => Held((nint)planes->age, nameof(FoamSimulation))).Map(ages => new SolvedFoam(ages, planes->window, frame));
        })));

    private delegate scheduling_status SceneCall(simulation_foam_scene* scene);

    private static scheduling_status Stated(OceanSimulation sea, OceanFoam foam, SceneCall call)
        => Read(Some(sea), ocean => {
            simulation_foam_scene scene = new() { ocean = (simulation_ocean*)ocean, foam = foam.Record };
            return call(&scene);
        });
}
