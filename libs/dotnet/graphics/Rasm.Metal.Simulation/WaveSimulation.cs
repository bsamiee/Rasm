using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.Traversals;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WaveScene(
    [property: Description("How fast a wave travels: the root of gravity times depth on shallow water, and of tension over the mass of each square meter on a drum")] Speed Speed) {
    [Description("How quickly motion dies")]
    public Frequency Damping { get; init; }

    [Description("Width of the band before an open side that takes in waves")]
    public UnitsNet.Length Shore { get; init; }

    [Description("What stands in the waves and reflects them")]
    public Seq<SimulationBody> Bodies { get; init; }

    [Description("Push on the surface across the box in meters a second squared, in the first channel")]
    public Option<FieldSource> Forcing { get; init; }

    [Description("Share of the speed across the box, from 0 to 1 in the first channel. The root of the depth over the deepest")]
    public Option<FieldSource> Speeds { get; init; }

    [Description("Heights in meters the surface takes, at rest, as this scene begins. Omit to go on from where it is")]
    public Option<FieldSource> Raised { get; init; }

    internal IO<BoundWaveScene> Bound(MetalRenderer renderer, Vector3 origin) {
        return from bodies in Bodies.MapM(body => body.Bound(renderer, origin))
               from forcing in Field(Forcing)
               from speeds in Field(Speeds)
               from raised in Field(Raised)
               select new BoundWaveScene(
                   new simulation_wave_scene {
                       speed = (float)Speed.MetersPerSecond, damping = (float)Damping.PerSecond, absorption = (float)Shore.Meters, passing = Passing ? 1u : 0u,
                   },
                   [.. bodies.Map(static body => body.Record)], forcing, speeds, raised, bodies.Map(static body => body.Field).Somes().Strict());

        IO<Option<IMTLTexture>> Field(Option<FieldSource> stated)
            => stated.Match(Some: field => field.Bound(renderer).Map(static texture => Some(texture)), None: static () => IO.pure(Option<IMTLTexture>.None));
    }

    private bool Passing => Bodies.Exists(static body => body.Shape.Passing) || Seq(Forcing, Speeds, Raised).Somes().Exists(static field => field.Passing);
}

internal sealed unsafe record BoundWaveScene(
    simulation_wave_scene Record, simulation_body[] Bodies, Option<IMTLTexture> Forcing, Option<IMTLTexture> Speeds, Option<IMTLTexture> Raised, Seq<IMTLTexture> Fields) {
    internal delegate scheduling_status SceneCall(simulation_wave_scene* scene);

    internal scheduling_status Stated(SceneCall call) {
        fixed (simulation_body* standing = Bodies) {
            simulation_wave_scene stated = Record with {
                bodies = standing,
                body_count = (nuint)Bodies.Length,
                forcing = SimulationLibrary.Pointer(Forcing),
                speeds = SimulationLibrary.Pointer(Speeds),
                raised = SimulationLibrary.Pointer(Raised),
            };
            scheduling_status status = call(&stated);
            GC.KeepAlive(this);
            return status;
        }
    }
}

public enum WaveQuantity {
    [Description("Meters")] Height = (int)simulation_wave_quantity.height,
    [Description("Meters a second at which the height grows")] Rate = (int)simulation_wave_quantity.rate,
    [Description("Slope along each axis")] Slope = (int)simulation_wave_quantity.slope,
    [Description("Share of each cell no body fills, for waves with something standing in them")] Openness = (int)simulation_wave_quantity.openness,
}

public sealed unsafe class WaveSimulation : SimulationSolver {
    private readonly Vector3 _origin;

    private WaveSimulation(MetalRenderer renderer, SimulationLibrary library, nint waves, Vector3 origin)
        : base(renderer, library, waves, static address => NativeMethods.simulation_waves_destroy((simulation_waves*)address)) => _origin = origin;

    internal static IO<WaveSimulation> Of(SimulationWorld world, SimulationLibrary library, SimulationDomain domain, UnitsNet.Length cell, WaveScene scene)
        => scene.Bound(world.Renderer, domain.Origin).Bind(bound => world.Made<simulation_waves, WaveSimulation>(nameof(WaveSimulation), (native, waves, error) => bound.Stated(stated => {
            simulation_domain box = domain.Record;
            return NativeMethods.simulation_waves_create(native, &box, (float)cell.Meters, stated, waves, error);
        }), (renderer, waves) => new WaveSimulation(renderer, library, waves, domain.Origin)));

    [Description("Holds from the next frame the world solves. Earlier ones keep the scenes they ran with")]
    public IO<Unit> Edit(WaveScene scene)
        => scene.Bound(Renderer, _origin).Bind(bound => IO.lift(() => Read(waves => SimulationLibrary.Called(error =>
            bound.Stated(stated => NativeMethods.simulation_waves_edit((simulation_waves*)waves, stated, error)), nameof(WaveSimulation)))));

    public IO<SolvedVolume> Solved(SimulationFrame frame, WaveQuantity quantity)
        => Solved(frame, quantity, _origin, (waves, instant, volume, error) =>
            NativeMethods.simulation_waves_field_read((simulation_waves*)waves, instant, (simulation_wave_quantity)quantity, volume, error));
}
