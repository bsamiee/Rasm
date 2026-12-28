using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Shading;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SimulationClock([property: Description("Time between two states a caller can ask for")] NodaTime.Duration Frame) {
    public static SimulationClock Film { get; } = new(NodaTime.Duration.FromSeconds(1d / 24d));

    [Description("Bytes kept for earlier states, which make their times quick to reach")]
    public ulong History { get; init; } = 1UL << 30;
}

public enum PressureSolver {
    [Description("The transform where no wall stands in the flow and all of it is about as heavy, multigrid elsewhere")] Automatic = (int)simulation_solver.automatic,
    Multigrid = (int)simulation_solver.multigrid,
    [Description("Exact, for a box without walls. It moves hot and cold matter alike")] Transform = (int)simulation_solver.transform,
}

public sealed record FluidResolution([property: Description("Side of a velocity cell. An axis shorter than one cell is flat")] UnitsNet.Length Cell) {
    [Description("Cells of what the flow carries along one velocity cell")]
    [Range(1, 8)] public uint Refinement { get; init; } = 1u;

    [Description("Most cells matter crosses in one step")]
    [Range(0.1d, 10d)] public float Courant { get; init; } = 2f;

    [Description("Most steps one frame is divided into")]
    [Range(1, 256)] public uint Steps { get; init; } = 8u;

    [Description("Multigrid cycles that solve the pressure of one step")]
    [Range(1, 32)] public uint Cycles { get; init; } = 4u;

    public PressureSolver Solver { get; init; }

    internal simulation_resolution Record(SimulationClock clock)
        => new() {
            cell = (float)Cell.Meters, refinement = Refinement, frame = (float)clock.Frame.TotalSeconds, courant = Courant, steps = Steps, cycles = Cycles,
            solver = (simulation_solver)Solver, history = clock.History,
        };
}

[Description("One quantity of a flow at one moment, with its unit, its place in the scene and what lies past its box")]
public sealed record SolvedVolume(IMTLTexture Texture, field_volume Reading) {
    public NodaTime.Duration Time => NodaTime.Duration.FromSeconds(Reading.time);
}

public sealed unsafe class FluidSimulation : SimulationSolver {
    private readonly Vector3 _origin;

    private FluidSimulation(MetalRenderer renderer, SimulationLibrary library, nint fluid, Vector3 origin)
        : base(renderer, library, fluid, static address => NativeMethods.simulation_fluid_destroy((simulation_fluid*)address)) => _origin = origin;

    internal static IO<FluidSimulation> Of(MetalRenderer renderer, SimulationLibrary library, SimulationDomain domain, FluidResolution resolution, FluidScene scene, SimulationClock clock)
        => scene.Bound(renderer, domain.Origin).Bind(bound => library.Made<simulation_fluid, FluidSimulation>(nameof(FluidSimulation), (native, fluid, error) => bound.Stated(stated => {
            (simulation_domain box, simulation_resolution cells) = (domain.Record, resolution.Record(clock));
            return NativeMethods.simulation_fluid_create(native, &box, &cells, stated, fluid, error);
        }), fluid => new FluidSimulation(renderer, library, fluid, domain.Origin)));

    [Description("Holds from the time the flow stands at. Earlier times keep the scenes they ran with")]
    public IO<Unit> Edit(FluidScene scene)
        => scene.Bound(Renderer, _origin).Bind(bound => IO.lift(() => Read(fluid => SimulationLibrary.Called(error =>
            bound.Stated(stated => NativeMethods.simulation_fluid_edit((simulation_fluid*)fluid, stated, error)), nameof(FluidSimulation)))));

    [Description("Reaches the frame nearest to a time, earlier or later")]
    public IO<Unit> Advance(NodaTime.Duration time)
        => IO.lift(() => Read(fluid => SimulationLibrary.Called(error => NativeMethods.simulation_fluid_advance((simulation_fluid*)fluid, time.TotalSeconds, Pace, error), time)));

    [Description("The quantity where the flow stands. Its texture stays whole until the next advance has ended")]
    public IO<SolvedVolume> Solved(FluidQuantity quantity)
        => IO.lift(() => Read(fluid => {
            field_volume found = default;
            field_volume* reading = &found;
            return SimulationLibrary.Called(error => NativeMethods.simulation_fluid_field_read((simulation_fluid*)fluid, (simulation_quantity)quantity, reading, error), quantity)
                .Bind(_ => Optional(Runtime.GetINativeObject<IMTLTexture>((nint)reading->volume.texture, owns: false)).ToFin(Fault.Of(MetalReason.Missing, quantity)))
                .Map(texture => new SolvedVolume(texture, *reading with { place = reading->place with { origin = _origin } }));
        }));
}
