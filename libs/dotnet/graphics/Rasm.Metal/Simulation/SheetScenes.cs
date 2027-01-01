using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WaveScene(
    Speed Speed) {
    public Frequency Damping { get; init; }
    public UnitsNet.Length Shore { get; init; }
    public Seq<SimulationBody> Bodies { get; init; }
    public Option<KernelResource> Forcing { get; init; }
    public Option<KernelResource> Speeds { get; init; }
    public Option<KernelResource> Raised { get; init; }

    internal unsafe IO<BoundScene<simulation_wave_scene>> Bound(MetalRenderer renderer)
        => BoundFields.Sheet(renderer, Bodies, static (ref row) => ref row.bodies, (fields, bodies, pins) => new simulation_wave_scene {
            speed = (float)Speed.MetersPerSecond, damping = (float)Damping.PerSecond, absorption = (float)Shore.Meters, passing = fields.Passing, bodies = bodies, follows = fields.Stated(pins),
            forcing = fields.Volume(Forcing), speeds = fields.Volume(Speeds), raised = fields.Volume(Raised),
        }, [Forcing, Speeds, Raised]);
}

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

    internal unsafe IO<BoundScene<simulation_shallow_scene>> Bound(MetalRenderer renderer)
        => BoundFields.Sheet(renderer, Bodies, static (ref row) => ref row.bodies, (fields, bodies, pins) => new simulation_shallow_scene {
            water = new() {
                depth = (float)Depth.Meters, friction = Friction, tension = Tension, viscosity = Viscosity, dispersion = Dispersion, seepage = (float)Seepage.MetersPerSecond,
                evaporation = (float)Evaporation.MetersPerSecond, wind = Wind, cycles = Cycles,
            },
            passing = fields.Passing, bodies = bodies, follows = fields.Stated(pins),
            bed = fields.Volume(Bed), raised = fields.Volume(Raised), inflow = fields.Volume(Inflow), pressure = fields.Volume(Pressure), sea = fields.Volume(Sea),
        }, [Bed, Raised, Inflow, Pressure, Sea]);
}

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

public sealed record ReactionScene(Reaction Pattern) {
    public Seq<SimulationBody> Bodies { get; init; }
    public Option<KernelResource> Raised { get; init; }
    public Option<KernelResource> Rates { get; init; }
    public Option<KernelResource> Pace { get; init; }
    public Option<KernelResource> Grain { get; init; }

    internal unsafe IO<BoundScene<simulation_reaction_scene>> Bound(MetalRenderer renderer)
        => BoundFields.Sheet(renderer, Bodies, static (ref row) => ref row.bodies, (fields, bodies, pins) => new simulation_reaction_scene {
            parameters = Pattern.Parameters(), passing = fields.Passing, bodies = bodies, follows = fields.Stated(pins),
            raised = fields.Volume(Raised), rates = fields.Volume(Rates), pace = fields.Volume(Pace), grain = fields.Volume(Grain),
        }, [Raised, Rates, Pace, Grain]);
}

public sealed record CrystalScene(Crystal Pattern) {
    public Seq<SimulationBody> Bodies { get; init; }
    public Option<KernelResource> Raised { get; init; }
    public Option<KernelResource> Vapor { get; init; }

    internal unsafe IO<BoundScene<simulation_crystal_scene>> Bound(MetalRenderer renderer)
        => BoundFields.Sheet(renderer, Bodies, static (ref row) => ref row.bodies, (fields, bodies, pins) => new simulation_crystal_scene {
            parameters = Pattern.Parameters(), passing = fields.Passing, bodies = bodies, follows = fields.Stated(pins), raised = fields.Volume(Raised), vapor = fields.Volume(Vapor),
        }, [Raised, Vapor]);
}
