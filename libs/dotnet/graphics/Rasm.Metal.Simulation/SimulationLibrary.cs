using System.ComponentModel;
using System.Numerics;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SimulationSettings {
    public static SimulationSettings Default { get; } = new();

    [Description("How much of the GPU the solvers and their pictures may take")]
    public GpuPace Pace { get; init; } = GpuPace.Shared;

    [Description("Compiled shader libraries searched beside the solvers' own")]
    public Seq<string> ShaderLibraries { get; init; }

    [Description("Folder that keeps compiled pipelines between runs. Omit to compile them each time")]
    public Option<string> Archives { get; init; }
}

internal sealed unsafe class SimulationLibrary : IDisposable {
    internal delegate scheduling_status LibraryCall(void** error);

    private delegate scheduling_status PictureCall(simulation_library* library, void** error);

    internal delegate scheduling_status Factory<TState>(simulation_library* library, TState** made, void** error) where TState : unmanaged;

    internal NativeResource Native { get; }

    internal scheduling_pace Pace { get; }

    private SimulationLibrary(simulation_library* library, scheduling_pace pace)
        => (Native, Pace) = (new NativeResource((nint)library, static address => NativeMethods.simulation_library_destroy((simulation_library*)address)), pace);

    internal scheduling_usage Usage => Native.Retained(static library => NativeMethods.simulation_library_usage_read((simulation_library*)library));

    // --- [OPENING]

    [Description("Makes what outlives the caller's renderer, on a renderer it owns, which keeps the library and the memory it asks for open")]
    internal static IO<T> Owned<T>(MetalRenderer renderer, Option<SimulationSettings> settings, Func<MetalRenderer, SimulationLibrary, IO<T>> make)
        => (from own in use(renderer.With())
            from library in Of(own, settings)
            from made in make(own, library)
            select made).BracketFail();

    [Description("Handle that closes its renderer once the last call on it has ended")]
    internal NativeResource Held(MetalRenderer renderer, nint made, Action<nint> destroy)
        => new(made, address => {
            destroy(address);
            renderer.Dispose();
        }, Native);

    internal static IO<SimulationLibrary> Of(MetalRenderer renderer, Option<SimulationSettings> settings) => Of(renderer, settings.IfNone(SimulationSettings.Default));

    private static IO<SimulationLibrary> Of(MetalRenderer renderer, SimulationSettings settings)
        => IO.lift(() => renderer.Opened(settings, queue => Try.lift(() => Opened(queue, renderer.Device.Name, renderer.Textures.NativeRoom, settings)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error)));

    private static Fin<SimulationLibrary> Opened(IMTL4CommandQueue queue, string device, (nint Function, nint Context) room, SimulationSettings settings) {
        using UnmanagedMemoryStream shaders = NativeCall.Shaders(typeof(SimulationLibrary).Assembly);
        using PinnedMemory pins = new();
        scheduling_shaders[] sources = [
            new() { bytes = shaders.PositionPointer, size = (nuint)shaders.Length },
            .. settings.ShaderLibraries.Map(path => new scheduling_shaders { path = pins.Text(path) }),
        ];
        scheduling_shaders* first = pins.Of<scheduling_shaders>(sources);
        sbyte* archives = (sbyte*)settings.Archives.Map(path => (nint)pins.Text(path)).IfNone(0);
        scheduling_memory memory = new() { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)room.Function, context = (void*)room.Context };
        simulation_library* made = null;
        simulation_library** opened = &made;
        return Answered(NativeMethods.simulation_interface_verify(NativeMethods.InterfaceDigest), typeof(NativeMethods), None)
            .Bind(_ => Called(error => NativeMethods.simulation_library_open(Pointer(queue), first, (nuint)sources.Length, archives, memory, opened, error), device))
            .Map(_ => new SimulationLibrary(*opened, settings.Pace.Parameters));
    }

    // --- [PICTURES]

    internal IO<Unit> Solved(GradientPicture picture)
        => Drawn(picture, (library, error) => {
            simulation_potential stated = picture.Record;
            return NativeMethods.simulation_potential_solve(library, &stated, Pace, error);
        });

    internal IO<Unit> Drawn(GrainPicture picture)
        => Drawn(picture, (library, error) => SimulationSolver.Read(Some(picture.Particles), particles => {
            simulation_drawing stated = new() {
                scene = picture.Scene, particles = (simulation_particles*)particles, target = Pointer(picture.Target), background = Pointer(picture.Background), depth = Pointer(picture.Depth),
                light = Pointer(picture.Light), transmission = Pointer(picture.Transmission), froxel_light = Pointer(picture.FroxelLight),
                froxel_transmission = Pointer(picture.FroxelTransmission), froxel_fluence = Pointer(picture.FroxelFluence),
            };
            return NativeMethods.simulation_draw(library, &stated, Pace, error);
        }));

    internal IO<Unit> Drawn(AtmospherePicture picture)
        => Drawn(picture, (library, error) => {
            simulation_atmosphere stated = new() {
                scene = picture.Scene, sky = Pointer(picture.Sky), clouds = Pointer(picture.Clouds), radiance = Pointer(picture.Radiance), transmission = Pointer(picture.Transmission),
                sunlight = Pointer(picture.Sunlight), panorama = Pointer(picture.Panorama), depth = Pointer(picture.Depth),
            };
            return NativeMethods.simulation_atmosphere_draw(library, &stated, Pace, error);
        });

    private IO<Unit> Drawn<TPicture>(TPicture picture, PictureCall call) where TPicture : class
        => IO.lift(() => Native.Retained(library => {
            Fin<Unit> drawn = Called(error => call((simulation_library*)library, error), typeof(TPicture).Name);
            GC.KeepAlive(picture);
            return drawn;
        }));

    // --- [CALLS]

    internal IO<TSolver> Made<TState, TSolver>(string solver, Factory<TState> create, Func<nint, TSolver> own) where TState : unmanaged
        => IO.lift(() => Native.Retained(library => {
            TState* state = null;
            TState** made = &state;
            return Called(error => create((simulation_library*)library, made, error), solver).Map(_ => own((nint)(*made)));
        }));

    internal static Fin<Unit> Called(LibraryCall call, object subject) {
        void* error = null;
        scheduling_status status = call(&error);
        GC.KeepAlive(call);
        NSError? told = Runtime.GetNSObject<NSError>((nint)error, owns: true);
        return Answered(status, Optional(told?.LocalizedFailureReason).Map<object>(static place => place).IfNone(subject),
            Optional(told).Map(static held => Error.New(new NSErrorException(held))));
    }

    private static Fin<Unit> Answered(scheduling_status status, object subject, Option<Error> cause)
        => status switch {
            scheduling_status.done => unit,
            scheduling_status.cancelled => Errors.Cancelled,
            scheduling_status.missing => Fault.Of(MetalReason.Missing, subject, inner: cause),
            scheduling_status.invalid => Fault.Of(MetalReason.Invalid, subject, inner: cause),
            scheduling_status.unsupported => Fault.Of(MetalReason.Unsupported, subject, inner: cause),
            scheduling_status.failed => Fault.Of(MetalReason.Failed, subject, inner: cause),
            scheduling_status.diverged => Fault.Of(MetalReason.Diverged, subject, inner: cause),
            scheduling_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: cause),
            scheduling_status.timed_out => Fault.Of(MetalReason.Stalled, subject, inner: cause),
        };

    internal static void* Pointer(INativeObject held) => (void*)(nint)held.Handle;

    internal static void* Pointer<T>(Option<T> held) where T : INativeObject => (void*)held.Map(static value => (nint)value.Handle).IfNone(0);

    // --- [CLEANUP]

    public void Dispose() => Native.Dispose();
}

public abstract unsafe class SimulationSolver : IDisposable {
    private protected delegate scheduling_status FieldCall(nint solver, simulation_frame* frame, field_volume* volume, void** error);

    private readonly Lock _gate = new();
    private readonly NativeResource _state;

    private protected scheduling_pace Pace { get; }

    private protected MetalRenderer Renderer { get; }

    private protected SimulationSolver(MetalRenderer renderer, SimulationLibrary library, nint state, Action<nint> destroy)
        => (_state, Pace, Renderer) = (library.Held(renderer, state, destroy), library.Pace, renderer);

    internal static TResult Read<TState, TResult>(Option<TState> state, Func<nint, TResult> read) where TState : SimulationSolver
        => state.Match(Some: held => held.Read(read), None: () => read(0));

    private protected TResult Read<TResult>(Func<nint, TResult> read)
        => _state.Retained(state => {
            lock (_gate)
                return read(state);
        });

    private protected Option<T> Shared<T>(Func<nint, nint> read) where T : class, INativeObject => Read(state => Optional(Runtime.GetINativeObject<T>(read(state), owns: false)));

    private protected IO<SolvedVolume> Solved<TQuantity>(SimulationFrame frame, TQuantity quantity, Vector3 origin, FieldCall call) where TQuantity : struct, Enum
        => IO.lift(() => frame.Read(instant => Read(solver => {
            field_volume found = default;
            field_volume* volume = &found;
            return SimulationLibrary.Called(error => call(solver, (simulation_frame*)instant, volume, error), quantity)
                .Bind(_ => Optional(Runtime.GetINativeObject<IMTLTexture>((nint)volume->volume.texture, owns: false)).ToFin(Fault.Of(MetalReason.Missing, quantity)))
                .Map(texture => new SolvedVolume(texture, *volume with { place = volume->place with { origin = origin } }, frame));
        })));

    public void Dispose() => _state.Dispose();
}
