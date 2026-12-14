using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rasm.RhinoCommon.PlugIns;
using Rhino.Geometry.Morphs;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate rasm_rhino_status Entry<T>(rasm_rhino_session* session, T* value) where T : unmanaged;

internal delegate rasm_rhino_status Registration(rasm_rhino_session* session, void* context, rasm_rhino_handle* handle);

internal delegate rasm_rhino_status GeometryEntry(void* source, void** made);

internal partial struct rasm_rhino_color {
    public static implicit operator rasm_rhino_color(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class NativeSession() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {

    // --- [LIFECYCLE]

    public static Fin<NativeSession> Open(Either<Skin, PlugIn> host)
        => host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly switch {
            var product when OperatingSystem.IsMacOSVersionAtLeast(27) =>
                PlugInRegistry.Identity(product).Bind(id => Try.lift(() => {
                    NativeSession held = new();
                    rasm_rhino_session* opened = null;
                    rasm_rhino_status status = NativeMethods.rasm_rhino_open(NativeMethods.InterfaceDigest, id, &opened);
                    held.SetHandle((nint)opened);
                    return status.ToFin(product, held);
                }).Run()),
            var product => Fault.Of(RhinoReason.Unsupported, product),
        };

    protected override bool ReleaseHandle() {
        NativeMethods.rasm_rhino_close((rasm_rhino_session*)handle);
        return true;
    }

    // --- [CALLS]

    public Fin<TResult> Invoke<T, TResult>(Entry<T> entry, Func<rasm_rhino_status, T, Fin<TResult>> answer) where T : unmanaged {
        T value = default;
        SafeHandleMarshaller<NativeSession>.ManagedToUnmanagedIn held = new();
        try {
            held.FromManaged(this);
            return answer(entry((rasm_rhino_session*)held.ToUnmanaged(), &value), value);
        } catch (ObjectDisposedException) when (IsClosed) {
            return answer(rasm_rhino_status.missing, value);
        } finally {
            held.Free();
        }
    }

    public IO<TResult> Call<T, TResult>(Entry<T> entry, Func<rasm_rhino_status, T, Fin<TResult>> answer) where T : unmanaged
        => IO.lift(() => Invoke(entry, answer)).OnUiThread();
}

internal static unsafe class NativeRows {
    internal static Fin<Seq<T>> Read<TRow, T>(object subject, Func<TRow, T> raised, Func<nint, rasm_rhino_status> entry) where TRow : unmanaged {
        StrongBox<Fin<Seq<T>>> result = new(Fault.Of(RhinoReason.Missing, subject));
        using GCHandle<Action<nint, nuint>> retained = new((rows, count) =>
            result.Value = Try.lift(() => toSeq(new ReadOnlySpan<TRow>((void*)rows, checked((int)count)).ToArray()).Map(raised).Strict()).Run());
        return entry(GCHandle<Action<nint, nuint>>.ToIntPtr(retained)).ToFin(subject, unit).Bind(_ => result.Value!);
    }

    internal static void Deliver(void* context, void* rows, nuint count) => GCHandle<Action<nint, nuint>>.FromIntPtr((nint)context).Target((nint)rows, count);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    internal static void Delivered(void* context, void* rows, nuint count) => Deliver(context, rows, count);

    internal static string Text(rasm_rhino_document_text value) => value.count is 0 ? "" : new((char*)value.units, 0, checked((int)value.count));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Native {

    // --- [AVAILABILITY]

    [SupportedOSPlatformGuard("macos")]
    public static bool Available => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    // --- [STATUS]

    extension(rasm_rhino_status status) {
        public Fin<T> ToFin<T>(object subject, T value, Option<int> index = default)
            => status switch {
                rasm_rhino_status.done => value,
                rasm_rhino_status.declined => Fault.Of(RhinoReason.Declined, subject, index),
                rasm_rhino_status.missing => Fault.Of(RhinoReason.Missing, subject, index),
                rasm_rhino_status.invalid => Fault.Of(RhinoReason.Invalid, subject, index),
                rasm_rhino_status.out_of_range => Fault.Of(RhinoReason.OutOfRange, subject, index),
                rasm_rhino_status.mismatched => Fault.Of(RhinoReason.Mismatched, subject, index),
                rasm_rhino_status.unsupported => Fault.Of(RhinoReason.Unsupported, subject, index),
                rasm_rhino_status.out_of_memory => Fault.Of(RhinoReason.OutOfMemory, subject, index),
                rasm_rhino_status.failed => Fault.Of(RhinoReason.Failed, subject, index),
            };
    }

    // --- [CALLS]

    [SupportedOSPlatform("macos")]
    public static IO<T> Call<T>(object subject, Entry<T> entry) where T : unmanaged
        => IO.lift(static () => Session.Native).Bind(session => session.Call(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos")]
    public static Fin<T> Invoke<T>(object subject, Entry<T> entry) where T : unmanaged
        => Session.Native.Bind(session => session.Invoke(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos")]
    public static IO<Option<T>> Find<T>(object subject, Entry<T> entry) where T : unmanaged
        => IO.lift(static () => Session.Native).Bind(session => session.Call(entry, Fin<Option<T>> (status, value) => status is rasm_rhino_status.declined ? Option<T>.None : status.ToFin(subject, Some(value))));

    [SupportedOSPlatform("macos")]
    public static IO<T> Made<T>(object subject, Entry<nint> entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase
        => Made<T>(subject, entry, None, member, line);

    [SupportedOSPlatform("macos")]
    public static IO<T> Made<T>(GeometryBase source, GeometryEntry entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase
        => Made<T>((member, line), Seq(source), (_, made) => entry((void*)Interop.NativeGeometryConstPointer(source), (void**)made), member, line);

    [SupportedOSPlatform("macos")]
    public static IO<T> Made<T>(object subject, Seq<GeometryBase> sources, Entry<nint> entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase
        => Made<T>(subject, entry, Some(sources), member, line);

    [SupportedOSPlatform("macos")]
    private static IO<T> Made<T>(object subject, Entry<nint> entry, Option<Seq<GeometryBase>> sources, string member, int line) where T : GeometryBase {
        Fin<GeometryBase> Produce() => Session.Native.Bind(session =>
            session.Invoke(entry, (status, address) => status.ToFin(subject, address)
                .Bind(held => Conversions.Required(Interop.CreateFromNativePointer(held), member: member, line: line))));
        return (from made in Products.Acquired(sources.Match(held => WithGeometry(held, Produce), () => IO.lift(Produce).OnUiThread()))
                from valid in Products.Of(() => made, member, line)
                from typed in IO.lift(Conversions.Cast<T>(valid, subject))
                select typed).BracketFail();
    }

    [SupportedOSPlatform("macos")]
    public static IO<T> WithGeometry<T>(Seq<GeometryBase> sources, Func<Fin<T>> work) {
        IO<T> invoke = IO.lift(() => {
            try {
                return work();
            } finally {
                GC.KeepAlive(sources);
            }
        });
        return Products.OnGeometry(sources, invoke);
    }

    [SupportedOSPlatform("macos")]
    public static IO<rasm_rhino_handle> Acquire(object subject, Entry<rasm_rhino_handle> add)
        => IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            session.Call<rasm_rhino_handle, rasm_rhino_handle>((native, handle) => Added(native, handle, add), (status, handle) => status.ToFin(subject, handle)),
            handle => session.Call<Unit, Unit>((native, _) => NativeMethods.rasm_rhino_release(native, handle), (status, _) => status is rasm_rhino_status.missing ? unit : status.ToFin(subject, unit))));

    [SupportedOSPlatform("macos")]
    private static rasm_rhino_status Added(rasm_rhino_session* session, rasm_rhino_handle* handle, Entry<rasm_rhino_handle> add) {
        Fin<rasm_rhino_status> added = Try.lift(() => add(session, handle)).Run();
        Conversions.Present(handle->pool is not 0 && !added.Exists(static status => status is rasm_rhino_status.done), *handle)
            .Iter(refused => NativeMethods.rasm_rhino_release(session, refused));
        return added.ThrowIfFail();
    }

    [SupportedOSPlatform("macos")]
    public static IO<rasm_rhino_handle> Register<TContext>(object subject, TContext context, Registration register) where TContext : class
        => Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            try {
                return register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
            } finally {
                Conversions.Present(handle->pool is 0, held).Iter(static unused => Freed(unused));
            }
        });

    // --- [MORPHS]

    internal static nint SpaceMorphPointer(SpaceMorph morph)
        => morph switch {
            _ when morph.GetType().Assembly != typeof(SpaceMorph).Assembly => 0,
            BendSpaceMorph bend => m_space_morph(bend),
            FlowSpaceMorph flow => m_space_morph(flow),
            MaelstromSpaceMorph maelstrom => m_space_morph(maelstrom),
            MeshCageMorph cage => m_space_morph(cage),
            SplopSpaceMorph splop => m_space_morph(splop),
            SporphSpaceMorph sporph => m_space_morph(sporph),
            StretchSpaceMorph stretch => m_space_morph(stretch),
            TaperSpaceMorph taper => m_space_morph(taper),
            TwistSpaceMorph twist => m_space_morph(twist),
            _ => 0,
        };

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(BendSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(FlowSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(MaelstromSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(MeshCageMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(SplopSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(SporphSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(StretchSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(TaperSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref nint m_space_morph(TwistSpaceMorph morph);

    // --- [CALLBACKS]

    [SupportedOSPlatform("macos")]
    public static rasm_rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rasm_rhino_status>> on, [CallerMemberName] string member = "") where TContext : class {
        try {
            return (GCHandle<object>.FromIntPtr((nint)context).Target is TContext held ? on(held) : Fault.Of(RhinoReason.Mismatched, typeof(TContext))) switch {
                Fin<rasm_rhino_status>.Succ { Value: var status } => status,
                var refused => Refused(refused, member),
            };
        } catch (Exception raised) {
            return Refused(Error.New(raised), member);
        }
    }

    private static rasm_rhino_status Refused(Fin<rasm_rhino_status> refused, string member)
        => Try.lift(() => Session.Run(() => refused, rasm_rhino_status.declined, member)).Run().IfFail(rasm_rhino_status.failed);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context)
        => ignore(Try.lift(() => Session.Run(Fin<Unit> () => Freed(GCHandle<object>.FromIntPtr((nint)context)), unit)).Run());

    private static Unit Freed(GCHandle<object> context) {
        using GCHandle<object> held = context;
        (held.Target as IDisposable)?.Dispose();
        return unit;
    }
}
