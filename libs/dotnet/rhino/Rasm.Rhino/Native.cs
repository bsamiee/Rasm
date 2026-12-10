using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rasm.Rhino.PlugIns;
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

    public static Fin<NativeSession> Open(Either<Skin, PlugIn> host) =>
        host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly switch {
            var product when OperatingSystem.IsMacOSVersionAtLeast(27) =>
                from id in PlugInRegistry.Identity(product)
                from session in Try.lift(() => {
                    rasm_rhino_session* opened = null;
                    return NativeMethods.rasm_rhino_open(NativeMethods.InterfaceDigest, id, &opened).ToFin(product, (nint)opened);
                }).Run()
                select new NativeSession { handle = session },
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
        try {
            DangerousAddRef(ref referenced);
            return answer(entry((rasm_rhino_session*)handle, &value), value);
        } catch (ObjectDisposedException) when (!referenced) {
            return answer(rasm_rhino_status.missing, value);
        } finally {
            if (referenced) DangerousRelease();
        }
    }

    public IO<TResult> Call<T, TResult>(Entry<T> entry, Func<rasm_rhino_status, T, Fin<TResult>> answer) where T : unmanaged =>
        IO.lift(() => Invoke(entry, answer)).OnUiThread();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Native {

    // --- [STATUS]

    extension(rasm_rhino_status status) {
        public Fin<T> ToFin<T>(object subject, T value) =>
            Enum.IsDefined(status)
                ? status switch {
                    rasm_rhino_status.done => value,
                    rasm_rhino_status.declined => Fault.Of(RhinoReason.Declined, subject),
                    rasm_rhino_status.missing => Fault.Of(RhinoReason.Missing, subject),
                    rasm_rhino_status.invalid => Fault.Of(RhinoReason.Invalid, subject),
                    rasm_rhino_status.out_of_range => Fault.Of(RhinoReason.OutOfRange, subject),
                    rasm_rhino_status.mismatched => Fault.Of(RhinoReason.Mismatched, subject),
                    rasm_rhino_status.unsupported => Fault.Of(RhinoReason.Unsupported, subject),
                    rasm_rhino_status.out_of_memory => Fault.Of(RhinoReason.OutOfMemory, subject),
                    rasm_rhino_status.failed => Fault.Of(RhinoReason.Failed, subject),
                }
                : Fault.Of(RhinoReason.Failed, subject);
    }

    // --- [CALLS]

    [SupportedOSPlatform("macos")]
    public static IO<T> Call<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => session.Call(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos")]
    public static Fin<T> Invoke<T>(object subject, Entry<T> entry) where T : unmanaged =>
        Session.Native.Bind(session => session.Invoke(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos")]
    public static IO<Option<T>> Find<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => session.Call(entry, Fin<Option<T>> (status, value) => status is rasm_rhino_status.declined ? Option<T>.None : status.ToFin(subject, Some(value))));

    [SupportedOSPlatform("macos")]
    public static IO<T> Made<T>(object subject, Entry<nint> entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase =>
        IO.lift(static () => Session.Native)
            .Bind(session => session.Call(entry, (status, address) => status.ToFin(subject, address).Map(Interop.CreateFromNativePointer)))
            .Bind(made => Products.Of(() => made, member, line))
            .Bind(held => IO.lift(Conversions.Cast<T>(held, subject)));

    [SupportedOSPlatform("macos")]
    public static IO<T> Made<T>(GeometryBase source, GeometryEntry entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase =>
        Made<T>((member, line), (_, made) => {
            rasm_rhino_status status = entry((void*)Interop.NativeGeometryConstPointer(source), (void**)made);
            GC.KeepAlive(source);
            return status;
        }, member, line);

    [SupportedOSPlatform("macos")]
    public static IO<rasm_rhino_handle> Acquire(object subject, Entry<rasm_rhino_handle> add) =>
        IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            session.Call(add, (status, handle) => status.ToFin(subject, handle)),
            handle => session.Call<Unit, Unit>((native, _) => NativeMethods.rasm_rhino_release(native, handle), (status, _) => status is rasm_rhino_status.missing ? unit : status.ToFin(subject, unit))));

    [SupportedOSPlatform("macos")]
    public static IO<rasm_rhino_handle> Register<TContext>(object subject, TContext context, Registration register) where TContext : class =>
        Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            rasm_rhino_status? status = null;
            try {
                status = register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
                return status.Value;
            } finally {
                if (status is not rasm_rhino_status.done)
                    Free(held);
            }
        });

    // --- [CALLBACKS]

    [SupportedOSPlatform("macos")]
    public static rasm_rhino_status Dispatch<TContext>(void* context, Func<TContext, Fin<rasm_rhino_status>> on, [CallerMemberName] string member = "") where TContext : class =>
        Session.Run(
            Fin<rasm_rhino_status> () => GCHandle<object>.FromIntPtr((nint)context).Target switch {
                TContext held => on(held),
                _ => Fault.Of(RhinoReason.Mismatched, typeof(TContext)),
            },
            rasm_rhino_status.declined,
            member);

    [SupportedOSPlatform("macos")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context) => Session.Run(IO.lift(() => Free(GCHandle<object>.FromIntPtr((nint)context))));

    private static void Free(GCHandle<object> context) {
        using GCHandle<object> held = context;
        if (held.Target is IDisposable owned)
            owned.Dispose();
    }
}
