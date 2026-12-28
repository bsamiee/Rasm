using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LiquidScene([property: Description("Most liquid parcels at once")] uint Capacity) {
    [Description("Corner of the volume to fill at first, in meters")]
    public Vector3 Start { get; init; }

    [Description("Size of the volume to fill. Zero starts with the sources alone")]
    public Vector3 Span { get; init; }

    public Vector3 Gravity { get; init; } = new(0, -9.80665f, 0);
    public Density Density { get; init; } = Density.FromKilogramsPerCubicMeter(998);
    public DynamicViscosity Viscosity { get; init; } = DynamicViscosity.FromPascalSeconds(0.001);
    [Description("Surface tension in newtons per meter")]
    public float Tension { get; init; } = 0.073f;
    public Angle Contact { get; init; } = Angle.FromDegrees(90);
    public float Spin { get; init; } = 1;
    [Description("Diffusivity of heat and dye in square meters per second")]
    public float Mixing { get; init; }
    [Description("Number of parcels to a full cell")]
    public float Rest { get; init; } = 8;
    public float Restitution { get; init; }
    public float Onset { get; init; } = 0.5f;
    public Speed Fastest { get; init; }
    public uint Cycles { get; init; } = 2;
    public uint Substeps { get; init; } = 2;
    public uint Seed { get; init; }
    public Seq<FluidSource> Sources { get; init; }
    public Seq<SimulationBody> Bodies { get; init; }
    [Description("A sheet over x and z carrying sea level in meters and three velocities in meters per second")]
    public Option<KernelResource> Sea { get; init; }

    internal unsafe IO<BoundScene> Bound(MetalRenderer renderer) {
        Seq<(simulation_fluid_source Record, Seq<FieldPart.Following> Follows)> sources = Sources.Map(static source => source.Stated(AmbientFluid.Water)).Strict();
        return from fields in BoundFields.Of(renderer, Sources.Map(static source => source.Shape) + Bodies.Map(static body => body.Shape),
                    FollowedRow.Of<simulation_liquid_scene, (simulation_fluid_source Record, Seq<FieldPart.Following> Follows)>(nameof(simulation_liquid_scene.sources), sources, static source => source.Follows)
                    + FollowedRow.Of<simulation_liquid_scene, SimulationBody>(nameof(simulation_liquid_scene.bodies), Bodies, static body => body.Follows))
               from sea in Sea.Traverse(held => BoundFields.Textured(renderer, held, MTLTextureType.k3D)).As()
               let given = Sources.Zip(sources, (source, stated) => stated.Record with { shape = source.Shape.Record(fields) }).ToArray()
               let standing = Bodies.Map(body => body.Record(fields)).ToArray()
               select new BoundScene((_, pins) => (nint)pins.Of<simulation_liquid_scene>(new[] {
                   new simulation_liquid_scene {
                       matter = new() {
                           gravity = Gravity, density = (float)Density.KilogramsPerCubicMeter, viscosity = (float)Viscosity.PascalSeconds, tension = Tension,
                           contact = (float)Contact.Radians, spin = Spin, mixing = Mixing, rest = Rest, restitution = Restitution, onset = Onset, fastest = (float)Fastest.MetersPerSecond,
                       },
                       start = Start, span = Span, seed = Seed, count = Capacity, substeps = Substeps, cycles = Cycles, sea = SimulationLibrary.Pointer(sea),
                       passing = BoundFields.Passing(fields.Shown + Sea.ToSeq()), follows = fields.Stated(pins),
                       sources = new() { first = pins.Of<simulation_fluid_source>(given), count = (uint)given.Length },
                       bodies = new() { first = pins.Of<simulation_body>(standing), count = (uint)standing.Length },
                   },
               }));
    }
}
