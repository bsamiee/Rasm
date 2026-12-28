using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Textures;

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

[Description("Motion of a flat flow in one frame, as a picture seen from the end of its thin axis. Its texture is whole for as long as the frame is held")]
public sealed record SolvedMotion(IMTLTexture Texture, [property: Description("How a reader takes the vectors of the picture")] motion_field Reading, SimulationFrame Frame) {
    [Description("The motion as a picture of values, to carry another picture along")]
    public Rasm.Imaging.Picture Picture => Rasm.Imaging.Picture.Of(TextureLease.Lent(Texture), new PixelContent.Values());
}

public sealed unsafe class FluidSimulation : SimulationSolver {
    private FluidSimulation(MetalRenderer renderer, SimulationLibrary library, nint fluid)
        : base(renderer, library, fluid, static address => NativeMethods.simulation_fluid_destroy((simulation_fluid*)address)) { }

    internal static IO<FluidSimulation> Of(SimulationWorld world, SimulationLibrary library, SimulationDomain domain, FluidResolution resolution, FluidScene scene)
        => scene.Bound(world.Renderer).Bind(bound => world.Made<simulation_fluid, FluidSimulation>(nameof(FluidSimulation), (native, fluid, error) => bound.Stated(stated => {
            (simulation_domain box, simulation_resolution cells) = (domain.Record, resolution.Record);
            return NativeMethods.simulation_fluid_create(native, &box, &cells, stated, fluid, error);
        }), (renderer, fluid) => new FluidSimulation(renderer, library, fluid)));

    [Description("Holds from the next frame the world solves. Earlier ones keep the scenes they ran with")]
    public IO<Unit> Edit(FluidScene scene)
        => scene.Bound(Renderer).Bind(bound => IO.lift(() => Read(fluid => SimulationLibrary.Called(error =>
            bound.Stated(stated => NativeMethods.simulation_fluid_edit((simulation_fluid*)fluid, stated, error)), nameof(FluidSimulation)))));

    public IO<SolvedVolume> Solved(SimulationFrame frame, FluidQuantity quantity)
        => Solved(frame, quantity, (fluid, instant, volume, error) =>
            NativeMethods.simulation_fluid_field_read((simulation_fluid*)fluid, instant, (simulation_quantity)quantity, volume, error));

    [Description("Motion of a flow one cell deep, for a scene that tracks it")]
    public IO<SolvedMotion> Motion(SimulationFrame frame)
        => IO.lift(() => frame.Read(instant => Read(fluid => {
            motion_field found = default;
            void* texture = null;
            motion_field* motion = &found;
            void** picture = &texture;
            return SimulationLibrary.Called(error => NativeMethods.simulation_fluid_motion_read((simulation_fluid*)fluid, (simulation_frame*)instant, motion, picture, error), FluidQuantity.Motion)
                .Bind(_ => Held((nint)(*picture), FluidQuantity.Motion)).Map(held => new SolvedMotion(held, *motion, frame));
        })));
}
