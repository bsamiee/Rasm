using System.Numerics;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LiquidScene(uint Capacity) {
    public Vector3 Start { get; init; }
    public Vector3 Span { get; init; }
    public Vector3 Gravity { get; init; } = new(0f, -(float)Acceleration.FromStandardGravity(1).MetersPerSecondSquared, 0f);
    public Density Density { get; init; } = Density.FromKilogramsPerCubicMeter(998);
    public DynamicViscosity Viscosity { get; init; } = DynamicViscosity.FromPascalSeconds(0.001);
    public float Tension { get; init; } = 0.073f;
    public Angle Contact { get; init; } = Angle.FromDegrees(90);
    public float Spin { get; init; } = 1;
    public float Mixing { get; init; }
    public float Rest { get; init; } = 8;
    public float Restitution { get; init; }
    public float Onset { get; init; } = 0.5f;
    public Speed Fastest { get; init; }
    public uint Cycles { get; init; } = 2;
    public uint Substeps { get; init; } = 2;
    public uint Seed { get; init; }
    public Seq<FluidSource> Sources { get; init; }
    public Seq<SimulationBody> Bodies { get; init; }
    public Option<KernelResource> Sea { get; init; }

    internal unsafe IO<BoundScene<simulation_liquid_scene>> Bound(MetalRenderer renderer)
        => BoundFields.Flow(renderer, AmbientFluid.Water, Sources, Bodies, static (ref row) => ref row.sources, static (ref row) => ref row.bodies,
            (fields, sources, bodies, pins) => new simulation_liquid_scene {
                matter = new() {
                    gravity = Gravity, density = (float)Density.KilogramsPerCubicMeter, viscosity = (float)Viscosity.PascalSeconds, tension = Tension,
                    contact = (float)Contact.Radians, spin = Spin, mixing = Mixing, rest = Rest, restitution = Restitution, onset = Onset, fastest = (float)Fastest.MetersPerSecond,
                },
                start = Start, span = Span, seed = Seed, count = Capacity, substeps = Substeps, cycles = Cycles, sea = fields.Volume(Sea),
                passing = fields.Passing, follows = fields.Stated(pins), sources = sources, bodies = bodies,
            }, volumes: [Sea]);
}
