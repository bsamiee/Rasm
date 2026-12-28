using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.Traversals;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WaveScene([property: Description("How fast a wave travels. Shallow water gives the root of gravity times depth")] Speed Speed) {
    [Description("How quickly motion dies")]
    public Frequency Damping { get; init; }

    [Description("Width of the band before an open side that takes in waves")]
    public UnitsNet.Length Shore { get; init; }

    [Description("Push on the surface in meters a second squared, in the first channel, one texel for each cell")]
    public Option<IMTLTexture> Forcing { get; init; }

    [Description("Depth of the water over the depth the speed belongs to, from 0 to 1 in the first channel, one texel for each cell")]
    public Option<IMTLTexture> Depth { get; init; }

    public Seq<SimulationBody> Bodies { get; init; }
}

public sealed unsafe class WaveSimulation : SimulationSolver {
    private readonly SimulationDomain _domain;

    private WaveSimulation(MetalRenderer renderer, SimulationLibrary library, nint waves, SimulationDomain domain)
        : base(renderer, library, waves, static address => NativeMethods.simulation_waves_destroy((simulation_waves*)address)) => _domain = domain;

    [Description("Height in meters, then its slope along each axis")]
    public Option<IMTLTexture> Surface => Shared<IMTLTexture>(static waves => (nint)NativeMethods.simulation_waves_surface_read((simulation_waves*)waves));

    [Description("Height in meters and its rate in meters a second")]
    public Option<IMTLTexture> State => Shared<IMTLTexture>(static waves => (nint)NativeMethods.simulation_waves_state_read((simulation_waves*)waves));

    internal static IO<WaveSimulation> Of(MetalRenderer renderer, SimulationLibrary library, SimulationDomain domain, UnitsNet.Length cell)
        => library.Made<simulation_waves, WaveSimulation>(nameof(WaveSimulation), (native, waves, error) => {
            simulation_domain box = domain.Record;
            return NativeMethods.simulation_waves_create(native, &box, (float)cell.Meters, waves, error);
        }, waves => new WaveSimulation(renderer, library, waves, domain));

    public IO<Unit> Advance(NodaTime.Duration interval, WaveScene scene)
        => scene.Bodies.MapM(body => body.Bound(Renderer, _domain.Origin)).Bind(bodies => IO.lift(() => Read(waves => SimulationLibrary.Called(error => {
            wave_step step = new() {
                domain = _domain.Record, speed = (float)scene.Speed.MetersPerSecond, damping = (float)scene.Damping.PerSecond, shore = (float)scene.Shore.Meters,
                interval = (float)interval.TotalSeconds,
            };
            simulation_body[] standing = [.. bodies.Map(static body => body.Record)];
            fixed (simulation_body* first = standing) {
                scheduling_status status = NativeMethods.simulation_waves_advance(
                    (simulation_waves*)waves, &step, SimulationLibrary.Pointer(scene.Forcing), SimulationLibrary.Pointer(scene.Depth), first, (nuint)standing.Length, Pace, error);
                GC.KeepAlive((scene, bodies));
                return status;
            }
        }, interval))));
}
