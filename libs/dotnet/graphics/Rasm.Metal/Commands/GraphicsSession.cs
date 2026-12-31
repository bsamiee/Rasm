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

    private sealed class Continuation(CommandStream stream) {
        internal Option<Error> Stopped { get; private set; }

        internal nint Next(double seconds)
            => Try.lift(() => (nint)stream.Continued(seconds).RootCommandBuffer.Handle).Run().IfFail(error => {
                Stopped = Some(error);
                return 0;
            });
    }

    internal NativeResource Native { get; }

    private GraphicsSession(graphics_session* session)
        => Native = new NativeResource((nint)session, static address => NativeMethods.graphics_session_destroy((graphics_session*)address));

    internal scheduling_usage Usage => Native.Retained(static session => NativeMethods.graphics_session_usage_read((graphics_session*)session));

    // --- [OPENING]

    internal static Fin<GraphicsSession> Of(MetalRenderer renderer)
        => renderer.Opened(renderer.Pipelines, queue => Try.lift(() => Opened(queue, renderer.Textures, renderer.Pipelines)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error));

    private static Fin<GraphicsSession> Opened(IMTL4CommandQueue queue, TexturePool textures, PipelineFiles pipelines) {
        using PinnedMemory pins = new();
        scheduling_opening opening = pipelines.Opening(path => (nint)pins.Text(path), textures);
        scheduling_opening* stated = &opening;
        graphics_session* session = null;
        graphics_session** opened = &session;
        void* error = null;
        void** told = &error;
        return NativeMethods.graphics_interface_verify(NativeMethods.InterfaceDigest).Answered(error: null, typeof(NativeMethods))
            .Bind(_ => {
                scheduling_status status = NativeMethods.graphics_session_open((void*)(nint)queue.Handle, stated, opened, told);
                GC.KeepAlive(queue);
                return status.Answered(*told, nameof(IMTL4CommandQueue));
            })
            .Map(_ => new GraphicsSession(*opened));
    }

    // --- [RECORDING]

    internal static Fin<HashMap<uint, IMTLResource>> Record(MetalRenderer renderer, CommandStream stream, PlannedOperation operation, PixelExtent size,
        Seq<PlannedResource> read, Seq<PlannedResource> written, Seq<IMTLResource> reached = default, Option<GraphicsStream> kept = default) {
        return from session in Of(renderer)
               from shaders in session.Shaders(renderer, operation.Library, operation.ShaderResource)
               from made in Try.lift(Fin<HashMap<uint, IMTLResource>> () => session.Native.Retained(address => Retained(shaders, library =>
                   Retained(kept.Map(static held => held.Native), frames => Encode((graphics_session*)address, (graphics_shaders*)library, (graphics_stream*)frames))))).Run()
               select made;

        static T Retained<T>(Option<NativeResource> part, Func<nint, T> call)
            => part.Match(Some: handle => handle.Retained(call), None: () => call(0));

        Fin<HashMap<uint, IMTLResource>> Encode(graphics_session* session, graphics_shaders* shaders, graphics_stream* frames) {
            using PinnedMemory pins = new();
            Seq<PlannedResource> resources = written + read;
            Option<PlannedResource>[] given = [.. toSeq(Range(0, resources.Map(static resource => (int)resource.Role + 1).Max(0)))
                .Map(role => resources.Find(resource => resource.Role == role && resource.Object.IsSome))];
            graphics_resource[] roles = [.. given.Select(static held => held.Bind(static resource => resource.Object.Map(known => new graphics_resource {
                @object = (void*)(nint)known.Handle, offset = resource.Offset, version = resource.Version,
            })).IfNone(default(graphics_resource)))];
            graphics_operation stated = new() {
                planner = (delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint>)operation.Planner,
                record = (void*)operation.Record(pins), shaders = shaders, stream = frames,
                request = operation.Request(operation.Size.IfNone(size), read.Map(static resource => resource.Role)),
                resources = pins.Of<graphics_resource>(roles), resource_count = (nuint)roles.Length,
                reached = (void**)pins.Of<nint>(reached.Map(static held => (nint)held.Handle).ToArray()), reached_count = (nuint)reached.Count,
            };
            graphics_operation* call = &stated;
            Fin<Unit> recorded = Write().BindFail(error => stream.Purpose is not CommandPurpose.Lent && error is { Count: 1, Head: Fault<MetalReason> fault } && fault.HasReason(MetalReason.Unsupported)
                ? Prepare().Bind(_ => Write()) : error);
            GC.KeepAlive(reached);
            return recorded.Map(_ => {
                Option<IMTLResource>[] held = [.. roles.Select((role, at) => given[at].Bind(static resource => resource.Object)
                    || Optional(Runtime.GetINativeObject<IMTLResource>((nint)role.@object, owns: true)).Map(stream.Resources.Hold))];
                return toHashMap(written.Choose(resource => held[resource.Role].Map(known => (resource.Role, known))));
            });

            Fin<Unit> Write() => Written(stream, operation.Name, (commands, retained, error) => NativeMethods.graphics_session_record(session, call, 1u, commands, retained, error));

            Fin<Unit> Prepare() {
                graphics_operation trial = *call;
                trial.resources = pins.Of<graphics_resource>(System.Array.ConvertAll(roles, static role => role with { version = 0UL }));
                void* error = null;
                return NativeMethods.graphics_session_prepare(session, &trial, 1u, seconds: null, &error).Answered(error, operation.Name);
            }
        }
    }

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
        return made.MapFail(continued.Stopped.IfNone);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void* Next(void* context, double seconds) => (void*)GCHandle<Continuation>.FromIntPtr((nint)context).Target.Next(seconds);

    // --- [PARTS]

    private Fin<Option<NativeResource>> Shaders(MetalRenderer renderer, Assembly library, Option<string> resource)
        => library == typeof(GraphicsSession).Assembly && resource.IsNone ? Option<NativeResource>.None
            : renderer.Opened((renderer.Pipelines, library, resource), _ => Shaders(library, resource)).Map(static shaders => Some(shaders));

    private Fin<NativeResource> Shaders(Assembly library, Option<string> resource)
        => Try.lift(() => Native.Retained(session => {
            using UnmanagedMemoryStream bytes = resource.Match(Some: name => NativeCall.Shaders(library, name), None: () => NativeCall.Shaders(library));
            scheduling_shaders source = new() { bytes = bytes.PositionPointer, size = (nuint)bytes.Length };
            graphics_shaders* shaders = null;
            graphics_shaders** made = &shaders;
            void* error = null;
            return NativeMethods.graphics_shaders_create((graphics_session*)session, &source, made, &error).Answered(error, library)
                .Map(_ => new NativeResource((nint)(*made), static address => NativeMethods.graphics_shaders_destroy((graphics_shaders*)address)));
        })).Run();

    // --- [CLEANUP]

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
