using Metal;
using Rasm.Imaging.Shading;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct FluidSource(fluid_source Record, Option<IMTLTexture> Field = default) {
    internal fluid_source Bound => Record with { shape = Record.shape with { @field = Field.Shaped(Record.shape.@field) } };
}

public readonly record struct FluidObstacle(fluid_obstacle Record, Option<IMTLTexture> Field = default) {
    internal fluid_obstacle Bound => Record with { shape = Record.shape with { @field = Field.Shaped(Record.shape.@field) } };
}

public sealed record FluidScene(fluid_parameters Fluid, simulation_air Air) {
    public Seq<FluidSource> Sources { get; init; }
    public Seq<FluidObstacle> Obstacles { get; init; }
    public Option<combustion_fuel> Fuel { get; init; }
    public Option<IMTLTexture> Force { get; init; }
}

public sealed unsafe class FluidSimulation : SolverState {
    private delegate scheduling_status SceneCall(simulation_scene* scene);

    private FluidSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    protected override void Destroy(nint value) => NativeMethods.simulation_fluid_destroy((simulation_fluid*)value);

    public NodaTime.Duration Time => Read(static state => NodaTime.Duration.FromSeconds(NativeMethods.simulation_fluid_time_read((simulation_fluid*)state)));

    public static IO<FluidSimulation> Create(SimulationLibrary library, simulation_domain domain, simulation_resolution resolution, FluidScene scene)
        => library.Create<simulation_fluid, FluidSimulation>(scene.Fluid, (native, result, error) => Stated(scene, settings => {
            (simulation_domain box, simulation_resolution cells) = (domain, resolution);
            return NativeMethods.simulation_fluid_create(native, &box, &cells, settings, result, error);
        }), static (owner, handle) => new(owner, handle));

    public IO<Unit> Change(FluidScene scene)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error =>
            Stated(scene, settings => NativeMethods.simulation_fluid_edit((simulation_fluid*)state, settings, error)), scene.Fluid)));

    public IO<Unit> Advance(NodaTime.Duration time)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error => NativeMethods.simulation_fluid_advance((simulation_fluid*)state, time.TotalSeconds, Pace, error), time)));

    public Option<IMTLTexture> Field(simulation_field field)
        => Shared<IMTLTexture>(state => (nint)NativeMethods.simulation_fluid_field_read((simulation_fluid*)state, field));

    private static scheduling_status Stated(FluidScene scene, SceneCall call) {
        ReadOnlySpan<fluid_source> sources = scene.Sources.Map(static source => source.Bound).AsSpan();
        ReadOnlySpan<fluid_obstacle> obstacles = scene.Obstacles.Map(static obstacle => obstacle.Bound).AsSpan();
        combustion_fuel fuel = scene.Fuel.IfNone(default(combustion_fuel));
        fixed (fluid_source* feeding = sources)
        fixed (fluid_obstacle* standing = obstacles) {
            simulation_scene stated = new() {
                fluid = scene.Fluid,
                air = scene.Air,
                sources = feeding,
                source_count = (nuint)sources.Length,
                obstacles = standing,
                obstacle_count = (nuint)obstacles.Length,
                fuel = scene.Fuel.IsSome ? &fuel : null,
                force = SimulationLibrary.Pointer(scene.Force),
            };
            return call(&stated);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShapeFields {
    extension(Option<IMTLTexture> field) {
        internal metal_table_texture_3d Shaped(metal_table_texture_3d stated)
            => field.Match(Some: static texture => new metal_table_texture_3d { handle = (ulong)(nint)texture.Handle }, None: () => stated);
    }
}
