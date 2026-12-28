using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Traversals;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WAVES]

public sealed record WaveScene(
    [property: Description("How fast a wave travels: the root of gravity times depth on shallow water, and of tension over the mass of each square meter on a drum")] Speed Speed) {
    [Description("How quickly motion dies")]
    public Frequency Damping { get; init; }

    [Description("Width of the band before an open side that takes in waves")]
    public UnitsNet.Length Shore { get; init; }

    [Description("What stands in the waves and reflects them")]
    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Push on the surface across the box in meters a second squared, in the first channel")]
    public Option<KernelResource> Forcing { get; init; }

    [Description("Share of the speed across the box, from 0 to 1 in the first channel. The root of the depth over the deepest")]
    public Option<KernelResource> Speeds { get; init; }

    [Description("Heights in meters the surface takes, at rest, as this scene begins. Omit to go on from where it is")]
    public Option<KernelResource> Raised { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer)
        => BoundSheet.Of(renderer, Field.Offset(static (ref simulation_wave_scene row) => ref row.bodies), Bodies, Forcing, Speeds, Raised).Map(sheet => new BoundScene((_, pins) => (nint)pins.Of<simulation_wave_scene>(new[] {
            new simulation_wave_scene {
                speed = (float)Speed.MetersPerSecond, damping = (float)Damping.PerSecond, absorption = (float)Shore.Meters, passing = sheet.Passing,
                bodies = new() { first = pins.Of<simulation_body>(sheet.Bodies), count = (uint)sheet.Bodies.Length }, follows = sheet.Fields.Stated(pins),
                forcing = SimulationLibrary.Pointer(sheet.Textures[0]), speeds = SimulationLibrary.Pointer(sheet.Textures[1]), raised = SimulationLibrary.Pointer(sheet.Textures[2]),
            },
        })));
}

// --- [SHALLOWS]

public sealed record ShallowWater([property: Description("Depth at rest and the greatest depth expected")] UnitsNet.Length Depth) {
    [Description("Manning roughness of the bed")]
    [Range(0, 1)] public float Friction { get; init; } = 0.025f;

    [Description("Surface tension in newtons per meter")]
    [Range(0, 1)] public float Tension { get; init; } = 0.073f;

    [Description("Kinematic viscosity in square meters per second")]
    [Range(0, 1)] public float Viscosity { get; init; } = 1e-6f;

    [Description("Share of the short waves that move at their own phase speed")]
    [Range(0, 1)] public float Dispersion { get; init; } = 1f;

    public Speed Seepage { get; init; }
    public Speed Evaporation { get; init; }
    [Description("Wind along x and z in meters per second")]
    public Vector2 Wind { get; init; }

    [Range(0, 32)] public uint Cycles { get; init; } = 2;
    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Elevation of the bed in meters relative to still water. Without it the bed is a depth below the surface")]
    public Option<KernelResource> Bed { get; init; }

    [Description("Initial surface elevation in meters, then speed along the first and second axes")]
    public Option<KernelResource> Raised { get; init; }

    [Description("Depth added each second, negative for a drain. Next two lanes carry velocity of the source")]
    public Option<KernelResource> Inflow { get; init; }

    [Description("Pressure in Pa over the surface")]
    public Option<KernelResource> Pressure { get; init; }

    [Description("Surface height and both velocities beyond the open sides")]
    public Option<KernelResource> Sea { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer)
        => BoundSheet.Of(renderer, Field.Offset(static (ref simulation_shallow_scene row) => ref row.bodies), Bodies, Bed, Raised, Inflow, Pressure, Sea).Map(sheet => new BoundScene((_, pins) => (nint)pins.Of<simulation_shallow_scene>(new[] {
            new simulation_shallow_scene {
                water = new() {
                    depth = (float)Depth.Meters, friction = Friction, tension = Tension, viscosity = Viscosity, dispersion = Dispersion, seepage = (float)Seepage.MetersPerSecond,
                    evaporation = (float)Evaporation.MetersPerSecond, wind = Wind, cycles = Cycles,
                },
                passing = sheet.Passing, bodies = new() { first = pins.Of<simulation_body>(sheet.Bodies), count = (uint)sheet.Bodies.Length }, follows = sheet.Fields.Stated(pins),
                bed = SimulationLibrary.Pointer(sheet.Textures[0]), raised = SimulationLibrary.Pointer(sheet.Textures[1]), inflow = SimulationLibrary.Pointer(sheet.Textures[2]),
                pressure = SimulationLibrary.Pointer(sheet.Textures[3]), sea = SimulationLibrary.Pointer(sheet.Textures[4]),
            },
        })));
}

// --- [FOAM]

[Description("White water left where crests break, kept on square rings around one middle, each twice as wide as the one inside it")]
public sealed record OceanFoam {
    [Description("Side of the first ring. A sea that repeats over a tile keeps its foam on that tile")]
    public UnitsNet.Length Size { get; init; } = UnitsNet.Length.FromMeters(120);

    [Description("Middle of the rings along the two axes of the water in meters, which can follow an eye")]
    public Vector2 Center { get; init; }

    [Range(1, 8)] public uint Rings { get; init; } = 4u;

    [Description("Squeeze of the surface at which foam starts and is full. 1 is a fold")]
    public Vector2 Breaking { get; init; } = new(0.35f, 0.9f);

    [Description("Travel of the foam over the water in meters a second")]
    public Vector2 Drift { get; init; } = new(0.15f, 0.05f);

    [Description("Time in which half of it is gone. Zero keeps it on breaking crests alone")]
    public NodaTime.Duration HalfLife { get; init; } = NodaTime.Duration.FromSeconds(4);

    [Description("Downward acceleration in units of gravity, from none to full")]
    public Vector2 Fall { get; init; } = new(0.3f, 0.6f);

    [Description("Spin drawing in air, from none to full")]
    public Vector2 Curl { get; init; }

    [Description("Closing speed at a collision, from none to full")]
    public Vector2 Impact { get; init; }

    [Description("Sharpness of a crest, from none to full")]
    public Vector2 Curvature { get; init; }

    [Description("Speeds between which the other sources count, from none to full")]
    public Vector2 Speed { get; init; }

    [Description("Share of cover formed each second at full strength. Zero takes the full crest at once")]
    public float Rate { get; init; } = 6f;

    [Description("Diffusivity of a patch")]
    public float Spreading { get; init; } = 0.004f;

    [Description("Share of the spread that follows the drift")]
    public float Streaking { get; init; } = 0.35f;

    [Description("Drops per square meter of new cover")]
    public float Spray { get; init; } = 20f;

    [Description("Bubbles per square meter of new cover")]
    public float Bubbles { get; init; } = 80f;

    [Description("Median diameter of a bubble or drop")]
    public float Bubble { get; init; } = 0.002f;

    [Description("Most drops and bubbles over the innermost window")]
    public uint Capacity { get; init; } = 8192u;

    internal simulation_foam Record
        => new() { window = new effect_water_window { center = Center, size = (float)Size.Meters, rings = Rings }, breaking = Breaking, drift = Drift, half_life = (float)HalfLife.TotalSeconds, fall = Fall, curl = Curl, impact = Impact, curvature = Curvature, speed = Speed, rate = Rate, spreading = Spreading, streaking = Streaking, spray = Spray, bubbles = Bubbles, bubble = Bubble, capacity = Capacity };

}

// --- [GROWTH]

[Description("Marks that form by themselves on a sheet or through a volume. Its heights are a relief, its amount a mask, and its arrival the order in which a picture comes or goes")]
public sealed record ReactionScene([property: Description("Kind, spacing and speed of the marks")] Reaction Pattern) {
    [Description("What the pattern cannot enter")]
    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Where it starts, from 0 to 1 in the first channel, and in the second the ground a pulse cannot enter yet. It adds to what has grown")]
    public Option<KernelResource> Raised { get; init; }

    [Description("The two rates of the pattern from place to place in the first two channels, in place of its own")]
    public Option<KernelResource> Rates { get; init; }

    [Description("Share of the speed at each place, from 0 to 1 in the first channel")]
    public Option<KernelResource> Pace { get; init; }

    [Description("Direction stripes run along from place to place in the first two channels, in place of that of the pattern")]
    public Option<KernelResource> Grain { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer)
        => BoundSheet.Of(renderer, Field.Offset(static (ref simulation_reaction_scene row) => ref row.bodies), Bodies, Raised, Rates, Pace, Grain).Map(sheet => new BoundScene((_, pins) => (nint)pins.Of<simulation_reaction_scene>(new[] {
            new simulation_reaction_scene {
                parameters = Pattern.Parameters(), passing = sheet.Passing, bodies = new() { first = pins.Of<simulation_body>(sheet.Bodies), count = (uint)sheet.Bodies.Length }, follows = sheet.Fields.Stated(pins),
                raised = SimulationLibrary.Pointer(sheet.Textures[0]), rates = SimulationLibrary.Pointer(sheet.Textures[1]), pace = SimulationLibrary.Pointer(sheet.Textures[2]), grain = SimulationLibrary.Pointer(sheet.Textures[3]),
            },
        })));
}

[Description("Ice growing from one nucleus or a field of seeds on a sheet")]
public sealed record CrystalScene([property: Description("Air temperature, vapor and speed of growth")] Crystal Pattern) {
    [Description("What the ice cannot enter")]
    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Initial share of ice in each cell. Left out, a nucleus forms in the center")]
    public Option<KernelResource> Raised { get; init; }

    [Description("Local multiple of the excess vapor in the air")]
    public Option<KernelResource> Vapor { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer)
        => BoundSheet.Of(renderer, Field.Offset(static (ref simulation_crystal_scene row) => ref row.bodies), Bodies, Raised, Vapor).Map(sheet => new BoundScene((_, pins) => (nint)pins.Of<simulation_crystal_scene>(new[] {
            new simulation_crystal_scene {
                parameters = Pattern.Parameters(), passing = sheet.Passing, bodies = new() { first = pins.Of<simulation_body>(sheet.Bodies), count = (uint)sheet.Bodies.Length }, follows = sheet.Fields.Stated(pins),
                raised = SimulationLibrary.Pointer(sheet.Textures[0]), vapor = SimulationLibrary.Pointer(sheet.Textures[1]),
            },
        })));
}

// --- [BINDING]

[Description("Bodies of a scene, the fields they follow and pictures that cover the whole box, in the order they were given")]
internal sealed record BoundSheet(simulation_body[] Bodies, BoundFields Fields, Seq<Option<IMTLTexture>> Textures, uint Passing) {
    internal static IO<BoundSheet> Of(MetalRenderer renderer, int list, Seq<SimulationBody> bodies, params Seq<Option<KernelResource>> covering)
        => from fields in BoundFields.Of(renderer, bodies.Map(static body => body.Shape), FollowedRow.Of(list, bodies, static body => body.Follows))
           from textures in covering.MapM(shown => shown.Traverse(held => BoundFields.Textured(renderer, held, MTLTextureType.k3D)).As())
           select new BoundSheet([.. bodies.Map(body => body.Record(fields))], fields, textures.Strict(), BoundFields.Passing(covering.Somes() + fields.Shown));
}
