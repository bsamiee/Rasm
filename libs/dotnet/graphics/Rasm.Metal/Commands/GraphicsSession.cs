using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe class GraphicsSession : MetalHandle {
    private delegate scheduling_status NativeCall(graphics_operation* operations, void** error);

    private readonly GCHandle<object> _room;

    private GraphicsSession(graphics_session* session, GCHandle<object> room) : base((nint)session) => _room = room;

    private graphics_session* Native => (graphics_session*)handle;

    internal scheduling_usage Usage => Retained(() => NativeMethods.graphics_session_usage_read(Native));

    protected override void Destroy(nint value) {
        NativeMethods.graphics_session_close((graphics_session*)value);
        _room.Dispose();
    }

    // --- [OPENING]

    internal static Fin<GraphicsSession> Open(IMTL4CommandQueue queue, Option<string> archives, Func<ulong, ulong> room) {
        GCHandle<object> context = new(room);
        Fin<GraphicsSession> opened = Try.lift(() => NativeMethods.graphics_interface_verify(NativeMethods.InterfaceDigest).Answered(null, typeof(NativeMethods))
            .Bind(_ => Opened(queue, archives, context))).Run();
        return opened.MapFail(error => {
            context.Dispose();
            return error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error;
        });
    }

    private static Fin<GraphicsSession> Opened(IMTL4CommandQueue queue, Option<string> archives, GCHandle<object> room) {
        using PinnedMemory pins = new();
        graphics_opening opening = new() {
            archives = (sbyte*)archives.Map(path => (nint)pins.Text(path)).IfNone(0),
            memory = new scheduling_memory { room = &Room, context = (void*)GCHandle<object>.ToIntPtr(room) },
        };
        graphics_session* session = null;
        void* error = null;
        return NativeMethods.graphics_session_open((void*)(nint)queue.Handle, &opening, &session, &error).Answered(error, nameof(IMTL4CommandQueue))
            .Map(_ => new GraphicsSession(session, room));
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static ulong Room(void* context, ulong bytes) {
        object? held = GCHandle<object>.FromIntPtr((nint)context).Target;
        return Try.lift(() => held is Func<ulong, ulong> room ? room(bytes) : 0UL).Run().IfFail(static _ => 0UL);
    }

    // --- [RECORDING]

    internal Fin<HashMap<(int Operation, uint Role), IMTLResource>> Record(CommandStream stream, Seq<PlannedOperation> operations, object subject) {
        using GCHandle<object> context = new(stream);
        scheduling_commands commands = new() {
            current = (void*)(nint)stream.Settled().RootCommandBuffer.Handle, longest = stream.Pace.Slice.TotalSeconds,
            next = &Next, context = (void*)GCHandle<object>.ToIntPtr(context),
        };
        (Fin<HashMap<(int Operation, uint Role), IMTLResource>> made, Option<NSObject> retained) = Recorded(&commands, operations, subject);
        ignore(retained.Iter(held => stream.Resources.Keep(held)));
        ignore(stream.Added(commands.seconds));
        return made;
    }

    internal (Fin<HashMap<(int Operation, uint Role), IMTLResource>> Made, Option<NSObject> Retained) Record(
        FrameCommands lent, Seq<PlannedOperation> operations, object subject) {
        scheduling_commands commands = new() {
            current = (void*)(nint)(lent switch {
                IMTLCommandBuffer buffer => buffer.Handle,
                IMTLComputeCommandEncoder encoder => encoder.Handle,
                IMTL4CommandBuffer buffer => buffer.Handle,
                IMTL4ComputeCommandEncoder encoder => encoder.Handle,
            }),
        };
        return Recorded(&commands, operations, subject);
    }

    private (Fin<HashMap<(int Operation, uint Role), IMTLResource>> Made, Option<NSObject> Retained) Recorded(
        scheduling_commands* commands, Seq<PlannedOperation> operations, object subject) {
        using PlannedCall call = new(operations);
        void* retained = null;
        void** kept = &retained;
        Fin<HashMap<(int Operation, uint Role), IMTLResource>> made = Called(call, (first, error) =>
            NativeMethods.graphics_session_record(Native, first, call.Count, commands, kept, error), subject).Map(_ => call.Made());
        return (made, Optional(Runtime.GetNSObject<NSObject>((nint)retained, owns: true)));
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void* Next(void* context, double seconds) {
        object? held = GCHandle<object>.FromIntPtr((nint)context).Target;
        return (void*)Try.lift(() => held is CommandStream stream ? (nint)stream.Continued(seconds).RootCommandBuffer.Handle : 0).Run().IfFail(static _ => 0);
    }

    private Fin<Unit> Called(PlannedCall call, NativeCall native, object subject)
        => Try.lift(() => Retained(() => {
            void* error = null;
            return native(call.Stated(), &error).Answered(error, subject);
        })).Run();

    // --- [RUNNING]

    internal Fin<NodaTime.Duration> Prepared(Seq<PlannedOperation> operations, object subject) {
        using PlannedCall call = new(operations);
        double seconds = 0d;
        double* predicted = &seconds;
        return Called(call, (first, error) => NativeMethods.graphics_session_prepare(Native, first, call.Count, predicted, error), subject)
            .Map(_ => NodaTime.Duration.FromSeconds(*predicted));
    }

    internal IO<HashMap<(int Operation, uint Role), IMTLResource>> Run(
        Seq<PlannedOperation> operations, GpuPace pace, object subject, Option<IProgress<double>> progress = default)
        => IO.liftAsync(environment => Task.Run(() => Running(operations, pace, subject, progress, environment.Token), CancellationToken.None))
            .Bind(static outcome => IO.lift(outcome));

    private Fin<HashMap<(int Operation, uint Role), IMTLResource>> Running(
        Seq<PlannedOperation> operations, GpuPace pace, object subject, Option<IProgress<double>> progress, CancellationToken token) {
        uint[] cancelled = [0u];
        double[] share = [0d];
        using PlannedCall call = new(operations);
        using PinnedMemory pins = new();
        graphics_submission submission = new() { pace = pace.Parameters, cancelled = pins.Of<uint>(cancelled), share = pins.Of<double>(share) };
        graphics_submission* submitted = &submission;
        using CancellationTokenRegistration stop = token.UnsafeRegister(static flag => Volatile.Write(ref ((uint[])flag!)[0], 1u), cancelled);
        using Timer watch = new(_ => ignore(progress.Iter(report => report.Report(Volatile.Read(ref share[0])))), state: null,
            Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        ignore(progress.IsSome && watch.Change(pace.Slice.ToTimeSpan(), pace.Slice.ToTimeSpan()));
        return Called(call, (first, error) => NativeMethods.graphics_session_run(Native, first, call.Count, submitted, error), subject).Map(_ => call.Made());
    }

    // --- [PARTS]

    internal Fin<GraphicsShaders> Shaders(Assembly library)
        => from name in Optional(library.GetName().Name).ToFin(Fault.Of(MetalReason.Missing, library))
           from stream in Optional(library.GetManifestResourceStream($"{name}.metallib") as UnmanagedMemoryStream).ToFin(Fault.Of(MetalReason.Missing, name))
           from made in Retained(() => {
               using UnmanagedMemoryStream owned = stream;
               scheduling_shaders source = new() { bytes = owned.PositionPointer, size = (nuint)owned.Length };
               graphics_shaders* shaders = null;
               void* error = null;
               return NativeMethods.graphics_shaders_create(Native, &source, &shaders, &error).Answered(error, name).Map(_ => new GraphicsShaders(shaders));
           })
           select made;
}

internal sealed unsafe class GraphicsShaders(graphics_shaders* shaders) : MetalHandle((nint)shaders) {
    protected override void Destroy(nint value) => NativeMethods.graphics_shaders_destroy((graphics_shaders*)value);
}

internal sealed unsafe class GraphicsStream : MetalHandle {
    private GraphicsStream(graphics_stream* stream) : base((nint)stream) { }

    internal static Fin<GraphicsStream> Create()
        => NativeMethods.graphics_stream_create() is var made && made is not null ? new GraphicsStream(made) : Fault.Of(MetalReason.OutOfMemory, nameof(graphics_stream));

    internal Unit Cleared() => Retained(() => fun(() => NativeMethods.graphics_stream_clear((graphics_stream*)handle))());

    internal Option<T> Read<T>(uint role) where T : class, IMTLResource
        => Retained(() => Optional(Runtime.GetINativeObject<T>((nint)NativeMethods.graphics_stream_resource_read((graphics_stream*)handle, role), owns: false)));

    protected override void Destroy(nint value) => NativeMethods.graphics_stream_destroy((graphics_stream*)value);
}
