using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal simulation_resolution Record
        => new() { cell = (float)Cell.Meters, refinement = Refinement, courant = Courant, steps = Steps, cycles = Cycles, solver = (simulation_solver)Solver };
}

public sealed unsafe class FluidSimulation : SimulationSolver {
    private readonly Vector3 _origin;

    private FluidSimulation(MetalRenderer renderer, SimulationLibrary library, nint fluid, Vector3 origin)
        : base(renderer, library, fluid, static address => NativeMethods.simulation_fluid_destroy((simulation_fluid*)address)) => _origin = origin;

    internal static IO<FluidSimulation> Of(SimulationWorld world, SimulationLibrary library, SimulationDomain domain, FluidResolution resolution, FluidScene scene)
        => scene.Bound(world.Renderer, domain.Origin).Bind(bound => world.Made<simulation_fluid, FluidSimulation>(nameof(FluidSimulation), (native, fluid, error) => bound.Stated(stated => {
            (simulation_domain box, simulation_resolution cells) = (domain.Record, resolution.Record);
            return NativeMethods.simulation_fluid_create(native, &box, &cells, stated, fluid, error);
        }), (renderer, fluid) => new FluidSimulation(renderer, library, fluid, domain.Origin)));

    [Description("Holds from the next frame the world solves. Earlier ones keep the scenes they ran with")]
    public IO<Unit> Edit(FluidScene scene)
        => scene.Bound(Renderer, _origin).Bind(bound => IO.lift(() => Read(fluid => SimulationLibrary.Called(error =>
            bound.Stated(stated => NativeMethods.simulation_fluid_edit((simulation_fluid*)fluid, stated, error)), nameof(FluidSimulation)))));

    public IO<SolvedVolume> Solved(SimulationFrame frame, FluidQuantity quantity)
        => Solved(frame, quantity, _origin, (fluid, instant, volume, error) =>
            NativeMethods.simulation_fluid_field_read((simulation_fluid*)fluid, instant, (simulation_quantity)quantity, volume, error));
}
