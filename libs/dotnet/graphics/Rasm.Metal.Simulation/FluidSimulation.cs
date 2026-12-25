using System.Runtime.InteropServices;
using Metal;
using NodaTime;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct FluidSource(fluid_source Record, Option<IMTLTexture> Field = default) {
    internal fluid_source Bound => Record with { shape = Record.shape with { field = Field.Shaped(Record.shape.field) } };
}

public readonly record struct FluidObstacle(fluid_obstacle Record, Option<IMTLTexture> Field = default) {
    internal fluid_obstacle Bound => Record with { shape = Record.shape with { field = Field.Shaped(Record.shape.field) } };
}

public sealed record FluidScene(fluid_parameters Fluid, simulation_air Air) {
    public Seq<FluidSource> Sources { get; init; }
    public Seq<FluidObstacle> Obstacles { get; init; }
    public Option<combustion_fuel> Fuel { get; init; }
    public Option<IMTLTexture> Force { get; init; }
}

public sealed record FluidDrawing(IMTLTexture Radiance, IMTLTexture Transmission) {
    public Option<IMTLTexture> Depth { get; init; }
    public Option<IMTLTexture> Deflection { get; init; }
    public uint LightCells { get; init; } = 24u;
}

public sealed unsafe class FluidSimulation : SolverState {
    private delegate simulation_status SceneCall(simulation_scene* scene, simulation_error** error);

    private FluidSimulation(SimulationLibrary library, nint state) : base(library, state) { }

    public static IO<FluidSimulation> Create(SimulationLibrary library, simulation_domain domain, simulation_resolution resolution, FluidScene scene)
        => IO.lift(() => {
            simulation_fluid* made = null;
            simulation_fluid** created = &made;
            lock (library.Gate)
                return Stated(scene, (native, error) => {
                    (simulation_domain box, simulation_resolution cells) = (domain, resolution);
                    return NativeMethods.simulation_fluid_create(library.Native, &box, &cells, native, created, error);
                }).Map(_ => new FluidSimulation(library, (nint)(*created)));
        });

    private protected override void Destroy(nint state) => NativeMethods.simulation_fluid_destroy((simulation_fluid*)state);

    // --- [ADVANCING]

    public Duration Time => Read(static state => Duration.FromSeconds(NativeMethods.simulation_fluid_time_read((simulation_fluid*)state)));

    public IO<Unit> Change(FluidScene scene)
        => IO.lift(() => Read(state => Stated(scene, (native, error) => NativeMethods.simulation_fluid_change((simulation_fluid*)state, native, error))));

    public IO<Unit> Advance(Duration time)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error => NativeMethods.simulation_fluid_advance((simulation_fluid*)state, time.TotalSeconds, error), time)));

    // --- [RESULTS]

    public Option<IMTLTexture> Field(simulation_field field)
        => Shared<IMTLTexture>(state => (nint)NativeMethods.simulation_fluid_field_read((simulation_fluid*)state, field));

    public IO<Unit> Draw(fire_layer layer, FluidDrawing drawing)
        => IO.lift(() => Read(state => SimulationLibrary.Called(error => {
            fire_layer placed = layer;
            simulation_drawing images = new() {
                radiance = SimulationLibrary.Pointer(drawing.Radiance),
                transmission = SimulationLibrary.Pointer(drawing.Transmission),
                depth = SimulationLibrary.Pointer(drawing.Depth),
                deflection = SimulationLibrary.Pointer(drawing.Deflection),
                light_cells = drawing.LightCells,
            };
            simulation_status status = NativeMethods.simulation_fluid_draw((simulation_fluid*)state, &placed, &images, error);
            GC.KeepAlive(drawing);
            return status;
        }, drawing)));

    // --- [SCENES]

    private static Fin<Unit> Stated(FluidScene scene, SceneCall call) {
        ReadOnlySpan<fluid_source> sources = scene.Sources.Map(static source => source.Bound).ToArray();
        ReadOnlySpan<fluid_obstacle> obstacles = scene.Obstacles.Map(static obstacle => obstacle.Bound).ToArray();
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
            simulation_scene* native = &stated;
            Fin<Unit> called = SimulationLibrary.Called(error => call(native, error), scene.Fluid);
            GC.KeepAlive(scene);
            return called;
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
