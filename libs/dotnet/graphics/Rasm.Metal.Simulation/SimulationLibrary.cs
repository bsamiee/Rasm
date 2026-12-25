using System.Resources;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using System.Text;
using Metal;
using Microsoft.Win32.SafeHandles;
using ObjCRuntime;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class SimulationLibrary : SafeHandleZeroOrMinusOneIsInvalid {
    internal delegate simulation_status NativeCall(simulation_error** error);

    internal Lock Gate { get; } = new();

    internal simulation_library* Native => (simulation_library*)handle;

    private SimulationLibrary(simulation_library* library) : base(ownsHandle: true) => SetHandle((nint)library);

    // --- [OPENING]

    public static Fin<SimulationLibrary> Open(IMTLDevice device, Option<GpuPace> pace = default, params ReadOnlySpan<string> shaderLibraries) {
        string[] paths = shaderLibraries.ToArray();
        return Try.lift(() => Opened(device, pace.IfNone(GpuPace.Default), paths)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);
    }

    private static Fin<SimulationLibrary> Opened(IMTLDevice device, GpuPace pace, ReadOnlySpan<string> paths) {
        using UnmanagedMemoryStream shaders = Embedded();
        Span<simulation_shaders> sources = stackalloc simulation_shaders[paths.Length + 1];
        try {
            for (int i = 0; i < paths.Length; i++)
                sources[i + 1].path = (sbyte*)Utf8StringMarshaller.ConvertToUnmanaged(paths[i]);
            fixed (simulation_shaders* first = sources) {
                first->bytes = shaders.PositionPointer;
                first->size = (nuint)shaders.Length;
                scheduling_pace kept = NativeMethods.scheduling_pace_shared with { command = (float)pace.Slice.TotalSeconds, share = (float)pace.Share };
                scheduling_pace* stated = &kept;
                simulation_library* made = null;
                simulation_library** opened = &made;
                simulation_shaders* held = first;
                nuint count = (nuint)sources.Length;
                return Called(error => NativeMethods.simulation_library_open(NativeMethods.InterfaceDigest, (void*)(nint)device.Handle, stated, held, count, opened, error), device.Name)
                    .Map(_ => new SimulationLibrary(*opened));
            }
        } finally {
            foreach (simulation_shaders source in sources)
                Utf8StringMarshaller.Free((byte*)source.path);
        }
    }

    private static UnmanagedMemoryStream Embedded() {
        string name = $"{typeof(SimulationLibrary).Assembly.GetName().Name}.metallib";
        return typeof(SimulationLibrary).Assembly.GetManifestResourceStream(name) as UnmanagedMemoryStream ?? throw new MissingManifestResourceException(name);
    }

    protected override bool ReleaseHandle() {
        NativeMethods.simulation_library_destroy(Native);
        return true;
    }

    // --- [USAGE]

    public simulation_usage Usage {
        get {
            lock (Gate)
                return NativeMethods.simulation_library_usage_read(Native);
        }
    }

    // --- [PICTURE]

    public IO<Unit> Draw(SimulationPicture picture)
        => IO.lift(() => {
            lock (Gate)
                return Called(error => {
                    simulation_drawing stated = new() {
                        layer = picture.Layer,
                        grains = picture.Grains,
                        light_cells = picture.LightCells,
                        fluid = (simulation_fluid*)picture.Fluid.Map(static fluid => fluid.DangerousGetHandle()).IfNone(0),
                        particles = (simulation_particles*)picture.Particles.Map(static particles => particles.DangerousGetHandle()).IfNone(0),
                        target = Pointer(picture.Target),
                        background = Pointer(picture.Background),
                        depth = Pointer(picture.Depth),
                        radiance = Pointer(picture.Radiance),
                        transmission = Pointer(picture.Transmission),
                        deflection = Pointer(picture.Deflection),
                    };
                    simulation_status status = NativeMethods.simulation_draw(Native, &stated, error);
                    GC.KeepAlive(picture);
                    return status;
                }, picture);
        });

    public IO<Unit> Draw(AtmospherePicture picture)
        => IO.lift(() => {
            lock (Gate)
                return Called(error => {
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
                    simulation_status status = NativeMethods.simulation_atmosphere_draw(Native, &stated, error);
                    GC.KeepAlive(picture);
                    return status;
                }, picture);
        });

    public IO<Unit> Draw(FogPicture picture)
        => IO.lift(() => {
            metal_local_light[] lamps = picture.Lamps.ToArray();
            lock (Gate)
                return Called(error => {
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
                        simulation_status status = NativeMethods.simulation_fog_draw(Native, &stated, error);
                        GC.KeepAlive(picture);
                        return status;
                    }
                }, picture);
        });

    // --- [POTENTIAL]

    public IO<Unit> Solve(PotentialPicture picture)
        => IO.lift(() => {
            lock (Gate)
                return Called(error => {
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
                    simulation_status status = NativeMethods.simulation_potential_solve(Native, &stated, error);
                    GC.KeepAlive(picture);
                    return status;
                }, picture);
        });

    // --- [NEIGHBORS]

    public IO<Unit> Index(IMTLBuffer points, uint count, neighbor_grid grid, IMTLBuffer offsets, IMTLBuffer ordered)
        => IO.lift(() => {
            lock (Gate)
                return Called(error => {
                    neighbor_grid stated = grid;
                    return NativeMethods.simulation_neighbors_index(Native, Pointer(points), count, &stated, Pointer(offsets), Pointer(ordered), error);
                }, grid);
        });

    // --- [STATUS]

    internal static Fin<Unit> Called(NativeCall call, object subject) {
        simulation_error* error = null;
        try {
            return call(&error) switch {
                simulation_status.done => unit,
                simulation_status.missing => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
                simulation_status.invalid or simulation_status.unsupported => Fault.Of(MetalReason.Refused, subject, inner: Cause(error)),
                simulation_status.failed or simulation_status.diverged => Fault.Of(MetalReason.Failed, subject, inner: Cause(error)),
                simulation_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
                simulation_status.endless => Fault.Of(MetalReason.Stalled, subject, inner: Cause(error)),
            };
        } finally {
            NativeMethods.simulation_error_destroy(error);
        }
    }

    private static Option<Error> Cause(simulation_error* error)
        => error is null ? None : Some(Error.New(Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)NativeMethods.simulation_error_message_read(error)))));

    internal static void* Pointer(INativeObject held) => (void*)(nint)held.Handle;

    internal static void* Pointer<T>(Option<T> held) where T : INativeObject => (void*)held.Map(static value => (nint)value.Handle).IfNone(0);
}

// --- [SOLVERS]

public abstract unsafe class SolverState : SafeHandleZeroOrMinusOneIsInvalid {
    private readonly SimulationLibrary _library;

    private protected SolverState(SimulationLibrary library, nint state) : base(ownsHandle: true) {
        SetHandle(state);
        bool held = false;
        library.DangerousAddRef(ref held);
        _library = library;
    }

    private protected abstract void Destroy(nint state);

    protected override bool ReleaseHandle() {
        Destroy(handle);
        _library.DangerousRelease();
        return true;
    }

    private protected T Read<T>(Func<nint, T> read) {
        bool held = false;
        try {
            DangerousAddRef(ref held);
            lock (_library.Gate)
                return read(handle);
        } finally {
            if (held)
                DangerousRelease();
        }
    }

    private protected Option<T> Shared<T>(Func<nint, nint> read) where T : class, INativeObject => Read(state => Optional(Runtime.GetINativeObject<T>(read(state), owns: false)));
}
