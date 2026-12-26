using System.Runtime.InteropServices;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class SimulationLibrary : MetalHandle {
    internal delegate simulation_status NativeCall(simulation_error** error);

    internal delegate simulation_status SolverFactory<T>(simulation_library* library, T** result, simulation_error** error) where T : unmanaged;

    private SimulationLibrary(simulation_library* library) : base((nint)library) { }

    protected override void Destroy(nint value) => NativeMethods.simulation_library_destroy((simulation_library*)value);

    private simulation_library* Native => (simulation_library*)handle;

    public simulation_usage Usage => Retained(() => NativeMethods.simulation_library_usage_read(Native));

    // --- [OPENING]

    public static IO<SimulationLibrary> Open(IMTLDevice device, Option<GpuPace> pace = default, params Seq<string> shaderLibraries)
        => IO.lift(() => Opened(device, pace.IfNone(GpuPace.Default), shaderLibraries))
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);

    private static Fin<SimulationLibrary> Opened(IMTLDevice device, GpuPace pace, Seq<string> paths) {
        using UnmanagedMemoryStream shaders = Embedded<SimulationLibrary>();
        using PinnedMemory pins = new();
        simulation_shaders[] sources = [
            new() { bytes = shaders.PositionPointer, size = (nuint)shaders.Length },
            .. paths.Map(path => new simulation_shaders { path = pins.Text(path) }),
        ];
        simulation_shaders* first = pins.Of<simulation_shaders>(sources);
        simulation_library* made = null;
        simulation_library** opened = &made;
        return Called(error => {
            scheduling_pace stated = pace.Parameters;
            return NativeMethods.simulation_library_open(NativeMethods.InterfaceDigest, (void*)(nint)device.Handle, &stated, first, (nuint)sources.Length, opened, error);
        }, device.Name).Map(_ => new SimulationLibrary(*opened));
    }

    internal IO<TSolver> Create<TState, TSolver>(object subject, SolverFactory<TState> create, Func<SimulationLibrary, nint, TSolver> own)
        where TState : unmanaged where TSolver : SolverState
        => IO.lift(() => Retained(() => {
            TState* state = null;
            TState** result = &state;
            return Called(error => create(Native, result, error), subject).Map(_ => own(this, (nint)(*result)));
        }));

    // --- [PICTURE]

    public IO<Unit> Draw(SimulationPicture picture)
        => Run(picture, error => SolverState.Read(picture.Particles, particles => SolverState.Read(picture.Fluid, fluid => {
            simulation_drawing stated = new() {
                layer = picture.Layer,
                grains = picture.Grains,
                light_cells = picture.LightCells,
                fluid = (simulation_fluid*)fluid,
                particles = (simulation_particles*)particles,
                target = Pointer(picture.Target),
                background = Pointer(picture.Background),
                depth = Pointer(picture.Depth),
                radiance = Pointer(picture.Radiance),
                transmission = Pointer(picture.Transmission),
                deflection = Pointer(picture.Deflection),
            };
            return NativeMethods.simulation_draw(Native, &stated, error);
        })));

    public IO<Unit> Draw(AtmospherePicture picture)
        => Run(picture, error => {
            simulation_atmosphere stated = new() {
                scene = picture.Scene,
                sky = Pointer(picture.Sky),
                clouds = Pointer(picture.Clouds),
                radiance = Pointer(picture.Radiance),
                transmission = Pointer(picture.Transmission),
                sunlight = Pointer(picture.Sunlight),
                panorama = Pointer(picture.Panorama),
                depth = Pointer(picture.Depth),
            };
            return NativeMethods.simulation_atmosphere_draw(Native, &stated, error);
        });

    public IO<Unit> Draw(FogPicture picture)
        => Run(picture, error => {
            ReadOnlySpan<metal_local_light> lamps = picture.Lamps.AsSpan();
            fixed (metal_local_light* first = lamps) {
                simulation_fog stated = new() {
                    fog = picture.Fog,
                    lamps = first,
                    lamp_count = (nuint)lamps.Length,
                    density = Pointer(picture.Density),
                    depth = Pointer(picture.Depth),
                    sunward = Pointer(picture.Sunward),
                    radiance = Pointer(picture.Radiance),
                    transmission = Pointer(picture.Transmission),
                };
                return NativeMethods.simulation_fog_draw(Native, &stated, error);
            }
        });

    public IO<Unit> Solve(PotentialPicture picture)
        => Run(picture, error => {
            simulation_potential stated = new() {
                problem = picture.Problem,
                cycles = picture.Cycles,
                source = Pointer(picture.Source),
                slopes = Pointer(picture.Slopes),
                guide = Pointer(picture.Guide),
                mask = Pointer(picture.Mask),
                held = Pointer(picture.Held),
                result = Pointer(picture.Result),
            };
            return NativeMethods.simulation_potential_solve(Native, &stated, error);
        });

    // --- [NEIGHBORS]

    public static Fin<nuint> NeighborOffsetBytes(neighbor_grid grid)
        => NativeMethods.simulation_neighbors_size_read(&grid) switch {
            0 => Fault.Of(MetalReason.Invalid, grid),
            var bytes => bytes,
        };

    public IO<Unit> Index(IMTLBuffer points, uint count, neighbor_grid grid, IMTLBuffer offsets, IMTLBuffer ordered)
        => Run(grid, error => {
            neighbor_grid stated = grid;
            return NativeMethods.simulation_neighbors_index(Native, Pointer(points), count, &stated, Pointer(offsets), Pointer(ordered), error);
        });

    // --- [STATUS]

    private IO<Unit> Run(object subject, NativeCall call) => IO.lift(() => Retained(() => Called(call, subject)));

    internal static Fin<Unit> Called(NativeCall call, object subject) {
        simulation_error* error = null;
        try {
            return call(&error) switch {
                simulation_status.done => unit,
                simulation_status.missing => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
                simulation_status.invalid => Fault.Of(MetalReason.Invalid, subject, inner: Cause(error)),
                simulation_status.unsupported => Fault.Of(MetalReason.Unsupported, subject, inner: Cause(error)),
                simulation_status.failed => Fault.Of(MetalReason.Failed, subject, inner: Cause(error)),
                simulation_status.diverged => Fault.Of(MetalReason.Diverged, subject, inner: Cause(error)),
                simulation_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
                simulation_status.endless => Fault.Of(MetalReason.Stalled, subject, inner: Cause(error)),
            };
        } finally {
            GC.KeepAlive(call);
            NativeMethods.simulation_error_destroy(error);
        }
    }

    private static Option<Error> Cause(simulation_error* error)
        => error is null ? None : Optional(Marshal.PtrToStringUTF8((nint)NativeMethods.simulation_error_message_read(error))).Map(static text => Error.New(text));

    internal static void* Pointer(INativeObject held) => (void*)(nint)held.Handle;

    internal static void* Pointer<T>(Option<T> held) where T : INativeObject => (void*)held.Map(static value => (nint)value.Handle).IfNone(0);
}

public abstract class SolverState : MetalHandle {
    private readonly Lock _gate = new();

    private protected SolverState(SimulationLibrary library, nint state) : base(state, library) { }

    internal static TResult Read<TState, TResult>(Option<TState> state, Func<nint, TResult> read) where TState : SolverState
        => state.Match(Some: held => held.Read(read), None: () => read(0));

    private protected TResult Read<TResult>(Func<nint, TResult> read)
        => Retained(() => {
            lock (_gate)
                return read(handle);
        });

    private protected Option<T> Shared<T>(Func<nint, nint> read) where T : class, INativeObject => Read(state => Optional(Runtime.GetINativeObject<T>(read(state), owns: false)));
}
