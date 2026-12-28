using System.ComponentModel;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Shading;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SimulationSettings {
    public static SimulationSettings Default { get; } = new();

    [Description("How much of the GPU the solvers and their pictures may take")]
    public WorkPace Pace { get; init; } = WorkPace.Shared;

    [Description("Compiled shader libraries searched beside the solvers' own")]
    public Seq<string> ShaderLibraries { get; init; }

    [Description("Compiled pipelines of the solvers. Without a folder they are compiled each time")]
    public PipelineFiles Pipelines { get; init; } = new();
}

internal sealed unsafe class SimulationLibrary : IDisposable {
    internal delegate scheduling_status LibraryCall(void** error);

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
        scheduling_opening opening = new() {
            archives = Named(settings.Pipelines.Folder), shipped = Named(settings.Pipelines.Shipped), script = Named(settings.Pipelines.Script),
            memory = new scheduling_memory { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)room.Function, context = (void*)room.Context },
        };
        scheduling_opening* stated = &opening;
        simulation_library* made = null;
        simulation_library** opened = &made;
        return NativeMethods.simulation_interface_verify(NativeMethods.InterfaceDigest).Answered(null, typeof(NativeMethods))
            .Bind(_ => Called(error => NativeMethods.simulation_library_open(Pointer(queue), first, (nuint)sources.Length, stated, opened, error), device))
            .Map(_ => new SimulationLibrary(*opened, settings.Pace.Parameters));

        sbyte* Named(Option<string> path) => (sbyte*)path.Map(held => (nint)pins.Text(held)).IfNone(0);
    }

    // --- [PICTURES]

    internal IO<Unit> Solved(GradientPicture picture)
        => IO.lift(() => Native.Retained(library => {
            Fin<Unit> solved = Called(error => {
                simulation_potential stated = picture.Record;
                return NativeMethods.simulation_potential_solve((simulation_library*)library, &stated, Pace, error);
            }, nameof(GradientPicture));
            GC.KeepAlive(picture);
            return solved;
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
        return status.Answered(error, subject);
    }

    internal static void* Pointer(INativeObject held) => (void*)(nint)held.Handle;

    internal static void* Pointer<T>(Option<T> held) where T : INativeObject => (void*)held.Map(static value => (nint)value.Handle).IfNone(0);

    // --- [CLEANUP]

    public void Dispose() => Native.Dispose();
}

public abstract unsafe class SimulationSolver : IDisposable {
    private protected delegate scheduling_status FieldCall(nint solver, simulation_frame* frame, field_picture* volume, void** error);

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

    private protected IO<SolvedVolume> Solved<TQuantity>(SimulationFrame frame, TQuantity quantity, FieldCall call) where TQuantity : struct, Enum
        => IO.lift(() => frame.Read(instant => Read(solver => {
            field_picture found = default;
            field_picture* volume = &found;
            return SimulationLibrary.Called(error => call(solver, (simulation_frame*)instant, volume, error), quantity)
                .Bind(_ => Held((nint)volume->picture.texture, quantity)).Map(texture => new SolvedVolume(texture, *volume, frame));
        })));

    [Description("Texture a frame owns")]
    private protected static Fin<IMTLTexture> Held(nint texture, object subject)
        => Optional(Runtime.GetINativeObject<IMTLTexture>(texture, owns: false)).ToFin(Fault.Of(MetalReason.Missing, subject));

    public void Dispose() => _state.Dispose();
}
