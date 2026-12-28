using System.ComponentModel;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe class GraphicsSession : IDisposable {
    internal delegate scheduling_status StreamCall(scheduling_commands* commands, void** retained, void** error);

    internal NativeResource Native { get; }

    private GraphicsSession(graphics_session* session)
        => Native = new NativeResource((nint)session, static address => NativeMethods.graphics_session_close((graphics_session*)address));

    internal scheduling_usage Usage => Native.Retained(static session => NativeMethods.graphics_session_usage_read((graphics_session*)session));

    // --- [OPENING]

    internal static Fin<GraphicsSession> Of(MetalRenderer renderer)
        => renderer.Opened(renderer.Pipelines, queue => Try.lift(() => Opened(queue, renderer.Textures, renderer.Pipelines)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error));

    private static Fin<GraphicsSession> Opened(IMTL4CommandQueue queue, TexturePool textures, PipelineFiles pipelines) {
        using PinnedMemory pins = new();
        (nint room, nint context) = textures.NativeRoom;
        scheduling_opening opening = new() {
            archives = Named(pipelines.Folder), shipped = Named(pipelines.Shipped), script = Named(pipelines.Script),
            memory = new scheduling_memory { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)room, context = (void*)context },
        };
        scheduling_opening* stated = &opening;
        graphics_session* session = null;
        graphics_session** opened = &session;
        void* error = null;
        void** told = &error;
        return NativeMethods.graphics_interface_verify(NativeMethods.InterfaceDigest).Answered(error: null, typeof(NativeMethods))
            .Bind(_ => NativeMethods.graphics_session_open((void*)(nint)queue.Handle, stated, opened, told).Answered(*told, nameof(IMTL4CommandQueue)))
            .Map(_ => new GraphicsSession(*opened));

        sbyte* Named(Option<string> path) => (sbyte*)path.Map(held => (nint)pins.Text(held)).IfNone(0);
    }

    // --- [RECORDING]

    [Description("Records an operation over resources into the commands of a stream, with what its plan goes on from. Answers all it wrote, held until the GPU ends")]
    internal static Fin<HashMap<uint, IMTLResource>> Record(MetalRenderer renderer, CommandStream commands, PlannedOperation operation, PixelExtent size, Seq<PlannedResource> resources,
        Seq<IMTLResource> reached = default, Option<GraphicsStream> kept = default)
        => Of(renderer).Bind(session => Shaders(renderer, operation.Library).Bind(shaders => {
            using PlannedCall call = new(operation, operation.Size.IfNone(size), resources) { Reached = reached, Stream = kept, Shaders = shaders };
            return session.Record(commands, call, operation.Name);
        }));

    private Fin<HashMap<uint, IMTLResource>> Record(CommandStream stream, PlannedCall call, object subject)
        => Written(stream, call, subject)
            .BindFail(error => stream.Purpose is not CommandPurpose.Lent && error is { Count: 1, Head: Fault<MetalReason> fault } && fault.HasReason(MetalReason.Unsupported)
                ? Prepared(call, subject).Bind(_ => Written(stream, call, subject))
                : error)
            .Map(_ => call.Made().Map(resource => stream.Resources.Hold(resource)));

    private Fin<Unit> Written(CommandStream stream, PlannedCall call, object subject)
        => Written(stream, subject, (commands, retained, error) => Native.Retained(session =>
            NativeMethods.graphics_session_record((graphics_session*)session, call.Stated(), 1u, commands, retained, error)));

    [Description("Compiles and measures an operation on blank pictures of its own")]
    private Fin<Unit> Prepared(PlannedCall call, object subject)
        => Try.lift(() => Native.Retained(session => {
            void* error = null;
            return NativeMethods.graphics_session_prepare((graphics_session*)session, call.Stated(dated: false), 1u, seconds: null, &error).Answered(error, subject);
        })).Run();

    [Description("Lets native code write into the commands of a stream, which holds what the call retains and opens further buffers as the work outgrows one")]
    internal static Fin<Unit> Written(CommandStream stream, object subject, StreamCall native) {
        Continuation continued = new(stream);
        using GCHandle<Continuation> context = new(continued);
        bool splits = stream.Purpose is CommandPurpose.Own;
        delegate* unmanaged[Cdecl]<void*, double, void*> next = &Next;
        scheduling_commands commands = new() {
            current = (void*)(nint)stream.Settled().RootCommandBuffer.Handle, longest = splits ? stream.Pace.Slice.TotalSeconds : 0d,
            next = splits ? next : null, context = (void*)GCHandle<Continuation>.ToIntPtr(context),
        };
        scheduling_commands* written = &commands;
        void* retained = null;
        void** kept = &retained;
        Fin<Unit> made = Try.lift(() => {
            void* error = null;
            return native(written, kept, &error).Answered(error, subject);
        }).Run();
        ignore(Optional(Runtime.GetNSObject<NSObject>((nint)retained, owns: true)).Iter(held => stream.Resources.Keep(held)));
        ignore(stream.Added(commands.seconds));
        return made.MapFail(error => continued.Stopped.IfNone(error));
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void* Next(void* context, double seconds) => (void*)GCHandle<Continuation>.FromIntPtr((nint)context).Target.Next(seconds);

    [Description("Opens the buffers native code goes on in. What kept one from opening is held, as native code learns no more than that it is to stop")]
    private sealed class Continuation(CommandStream stream) {
        internal Option<Error> Stopped { get; private set; }

        internal nint Next(double seconds)
            => Try.lift(() => (nint)stream.Continued(seconds).RootCommandBuffer.Handle).Run().IfFail(error => {
                Stopped = Some(error);
                return 0;
            });
    }

    // --- [PARTS]

    [Description("Shaders of another library, read once for this GPU. None for those of this one")]
    internal static Fin<Option<GraphicsShaders>> Shaders(MetalRenderer renderer, Assembly library)
        => library == typeof(GraphicsSession).Assembly ? Option<GraphicsShaders>.None
            : Of(renderer).Bind(session => renderer.Opened((renderer.Pipelines, library), _ => session.Shaders(library))).Map(static shaders => Some(shaders));

    private Fin<GraphicsShaders> Shaders(Assembly library)
        => Try.lift(() => Native.Retained(session => {
            using UnmanagedMemoryStream bytes = NativeCall.Shaders(library);
            scheduling_shaders source = new() { bytes = bytes.PositionPointer, size = (nuint)bytes.Length };
            graphics_shaders* shaders = null;
            graphics_shaders** made = &shaders;
            void* error = null;
            return NativeMethods.graphics_shaders_create((graphics_session*)session, &source, made, &error).Answered(error, library).Map(_ => new GraphicsShaders(*made));
        })).Run();

    public void Dispose() => Native.Dispose();
}

internal sealed unsafe class GraphicsShaders(graphics_shaders* shaders) : IDisposable {
    internal NativeResource Native { get; } = new((nint)shaders, static address => NativeMethods.graphics_shaders_destroy((graphics_shaders*)address));

    public void Dispose() => Native.Dispose();
}

internal sealed unsafe class GraphicsStream : IDisposable {
    internal NativeResource Native { get; }

    private GraphicsStream(graphics_stream* stream)
        => Native = new NativeResource((nint)stream, static address => NativeMethods.graphics_stream_destroy((graphics_stream*)address));

    internal static Fin<GraphicsStream> Create() {
        graphics_stream* made = NativeMethods.graphics_stream_create();
        return made is null ? Fault.Of(MetalReason.OutOfMemory, nameof(graphics_stream)) : new GraphicsStream(made);
    }

    internal Unit Cleared()
        => Native.Retained(static stream => {
            NativeMethods.graphics_stream_clear((graphics_stream*)stream);
            return unit;
        });

    internal Option<T> Read<T>(uint role) where T : class, IMTLResource
        => Native.Retained(stream => Optional(Runtime.GetINativeObject<T>((nint)NativeMethods.graphics_stream_resource_read((graphics_stream*)stream, role), owns: false)));

    public void Dispose() => Native.Dispose();
}
