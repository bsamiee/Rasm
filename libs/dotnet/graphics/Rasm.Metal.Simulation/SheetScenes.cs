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
    Speed Speed) {
    public Frequency Damping { get; init; }

    public UnitsNet.Length Shore { get; init; }

    public Seq<SimulationBody> Bodies { get; init; }

    public Option<KernelResource> Forcing { get; init; }

    public Option<KernelResource> Speeds { get; init; }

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

public sealed record ShallowWater(UnitsNet.Length Depth) {
    [Range(0, 1)] public float Friction { get; init; } = 0.025f;

    [Range(0, 1)] public float Tension { get; init; } = 0.073f;

    [Range(0, 1)] public float Viscosity { get; init; } = 1e-6f;

    [Range(0, 1)] public float Dispersion { get; init; } = 1f;

    public Speed Seepage { get; init; }
    public Speed Evaporation { get; init; }
    public Vector2 Wind { get; init; }

    [Range(0, 32)] public uint Cycles { get; init; } = 2;
    public Seq<SimulationBody> Bodies { get; init; }

    public Option<KernelResource> Bed { get; init; }

    public Option<KernelResource> Raised { get; init; }

    public Option<KernelResource> Inflow { get; init; }

    public Option<KernelResource> Pressure { get; init; }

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

public sealed record OceanFoam {
    public UnitsNet.Length Size { get; init; } = UnitsNet.Length.FromMeters(120);

    public Vector2 Center { get; init; }

    [Range(1, 8)] public uint Rings { get; init; } = 4u;

    public Vector2 Breaking { get; init; } = new(0.35f, 0.9f);

    public Vector2 Drift { get; init; } = new(0.15f, 0.05f);

    public NodaTime.Duration HalfLife { get; init; } = NodaTime.Duration.FromSeconds(4);

    public Vector2 Fall { get; init; } = new(0.3f, 0.6f);

    public Vector2 Curl { get; init; }

    public Vector2 Impact { get; init; }

    public Vector2 Curvature { get; init; }

    public Vector2 Speed { get; init; }

    public float Rate { get; init; } = 6f;

    public float Spreading { get; init; } = 0.004f;

    public float Streaking { get; init; } = 0.35f;

    public float Spray { get; init; } = 20f;

    public float Bubbles { get; init; } = 80f;

    public float Bubble { get; init; } = 0.002f;

    public uint Capacity { get; init; } = 8192u;

    internal simulation_foam Record
        => new() { window = new effect_water_window { center = Center, size = (float)Size.Meters, rings = Rings }, breaking = Breaking, drift = Drift, half_life = (float)HalfLife.TotalSeconds, fall = Fall, curl = Curl, impact = Impact, curvature = Curvature, speed = Speed, rate = Rate, spreading = Spreading, streaking = Streaking, spray = Spray, bubbles = Bubbles, bubble = Bubble, capacity = Capacity };

}

// --- [GROWTH]

public sealed record ReactionScene(Reaction Pattern) {
    public Seq<SimulationBody> Bodies { get; init; }

    public Option<KernelResource> Raised { get; init; }

    public Option<KernelResource> Rates { get; init; }

    public Option<KernelResource> Pace { get; init; }

    public Option<KernelResource> Grain { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer)
        => BoundSheet.Of(renderer, Field.Offset(static (ref simulation_reaction_scene row) => ref row.bodies), Bodies, Raised, Rates, Pace, Grain).Map(sheet => new BoundScene((_, pins) => (nint)pins.Of<simulation_reaction_scene>(new[] {
            new simulation_reaction_scene {
                parameters = Pattern.Parameters(), passing = sheet.Passing, bodies = new() { first = pins.Of<simulation_body>(sheet.Bodies), count = (uint)sheet.Bodies.Length }, follows = sheet.Fields.Stated(pins),
                raised = SimulationLibrary.Pointer(sheet.Textures[0]), rates = SimulationLibrary.Pointer(sheet.Textures[1]), pace = SimulationLibrary.Pointer(sheet.Textures[2]), grain = SimulationLibrary.Pointer(sheet.Textures[3]),
            },
        })));
}

public sealed record CrystalScene(Crystal Pattern) {
    public Seq<SimulationBody> Bodies { get; init; }

    public Option<KernelResource> Raised { get; init; }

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

internal sealed record BoundSheet(simulation_body[] Bodies, BoundFields Fields, Seq<Option<IMTLTexture>> Textures, uint Passing) {
    internal static IO<BoundSheet> Of(MetalRenderer renderer, int list, Seq<SimulationBody> bodies, params Seq<Option<KernelResource>> covering)
        => from fields in BoundFields.Of(renderer, bodies.Map(static body => body.Shape), FollowedRow.Of(list, bodies, static body => body.Follows))
           from textures in covering.MapM(shown => shown.Traverse(held => BoundFields.Textured(renderer, held, MTLTextureType.k3D)).As())
           select new BoundSheet([.. bodies.Map(body => body.Record(fields))], fields, textures.Strict(), BoundFields.Passing(covering.Somes() + fields.Shown));
}
