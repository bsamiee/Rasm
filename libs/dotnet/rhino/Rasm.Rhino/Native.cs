using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rasm.Rhino.PlugIns;
using Rhino.Geometry.Morphs;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate rasm_rhino_status Entry<T>(rasm_rhino_session* session, T* value) where T : unmanaged;

internal delegate rasm_rhino_status Registration(rasm_rhino_session* session, void* context, rasm_rhino_handle* handle);

internal delegate rasm_rhino_status GeometryEntry(void* source, void** made);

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
        bool referenced = false;
        try
        {
            DangerousAddRef(ref referenced);
            return answer(entry((rasm_rhino_session*)handle, &value), value);
        } catch (ObjectDisposedException) when (!referenced)
        {
            return answer(rasm_rhino_status.missing, value);
        } finally
        {
            if (referenced)
                DangerousRelease();
        }
    }

    public IO<TResult> Call<T, TResult>(Entry<T> entry, Func<rasm_rhino_status, T, Fin<TResult>> answer) where T : unmanaged
        => IO.lift(() => Invoke(entry, answer)).OnUiThread();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Native {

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
            try
            {
                return work();
            } finally
            {
                GC.KeepAlive(sources);
            }
        });
        return Products.OnGeometry(sources, invoke);
    }

    [SupportedOSPlatform("macos")]
    public static IO<rasm_rhino_handle> Acquire(object subject, Entry<rasm_rhino_handle> add)
        => IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            session.Call<rasm_rhino_handle, rasm_rhino_handle>((native, handle) => {
                rasm_rhino_status status = rasm_rhino_status.failed;
                try
                {
                    status = add(native, handle);
                    return status;
                } finally
                {
                    if (status is not rasm_rhino_status.done && handle->pool is not 0)
                        _ = NativeMethods.rasm_rhino_release(native, *handle);
                }
            }, (status, handle) => status.ToFin(subject, handle)),
            handle => session.Call<Unit, Unit>((native, _) => NativeMethods.rasm_rhino_release(native, handle), (status, _) => status is rasm_rhino_status.missing ? unit : status.ToFin(subject, unit))));

    [SupportedOSPlatform("macos")]
    public static IO<rasm_rhino_handle> Register<TContext>(object subject, TContext context, Registration register) where TContext : class
        => Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            try
            {
                return register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
            } finally
            {
                if (handle->pool is 0)
                    Free(held);
            }
        });

    // --- [MORPHS]

    internal static nint SpaceMorphPointer(SpaceMorph morph)
        => morph switch {
            BendSpaceMorph bend when bend.GetType() == typeof(BendSpaceMorph) => m_space_morph(bend),
            FlowSpaceMorph flow when flow.GetType() == typeof(FlowSpaceMorph) => m_space_morph(flow),
            MaelstromSpaceMorph maelstrom when maelstrom.GetType() == typeof(MaelstromSpaceMorph) => m_space_morph(maelstrom),
            MeshCageMorph cage when cage.GetType() == typeof(MeshCageMorph) => m_space_morph(cage),
            SplopSpaceMorph splop when splop.GetType() == typeof(SplopSpaceMorph) => m_space_morph(splop),
            SporphSpaceMorph sporph when sporph.GetType() == typeof(SporphSpaceMorph) => m_space_morph(sporph),
            StretchSpaceMorph stretch when stretch.GetType() == typeof(StretchSpaceMorph) => m_space_morph(stretch),
            TaperSpaceMorph taper when taper.GetType() == typeof(TaperSpaceMorph) => m_space_morph(taper),
            TwistSpaceMorph twist when twist.GetType() == typeof(TwistSpaceMorph) => m_space_morph(twist),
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
    public static rasm_rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rasm_rhino_status>> on, [CallerMemberName] string member = "") where TContext : class
        => Try.lift(() => Session.Run(
            Fin<rasm_rhino_status> () => GCHandle<object>.FromIntPtr((nint)context).Target switch {
                TContext held => on(held),
                _ => Fault.Of(RhinoReason.Mismatched, typeof(TContext)),
            },
            rasm_rhino_status.declined,
            member)).Run().IfFail(rasm_rhino_status.failed);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context)
        => ignore(Try.lift(() => Session.Run(Fin<Unit> () => {
            Free(GCHandle<object>.FromIntPtr((nint)context));
            return unit;
        }, unit)).Run());

    private static void Free(GCHandle<object> context) {
        using GCHandle<object> held = context;
        (held.Target as IDisposable)?.Dispose();
    }
}
