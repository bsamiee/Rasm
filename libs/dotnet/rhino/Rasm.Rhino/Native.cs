using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

internal delegate RasmRhinoStatus Entry<T>(RasmRhinoSession* session, T* value) where T : unmanaged;

internal delegate RasmRhinoStatus Registration(RasmRhinoSession* session, void* context, RasmRhinoHandle* handle);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class NativeSession() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true) {

    // --- [LIFECYCLE]

    public static Fin<NativeSession> Open(Either<Skin, PlugIn> host) =>
        host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly switch {
            var product when OperatingSystem.IsMacOSVersionAtLeast(27) =>
                from declared in Optional(product.GetCustomAttribute<GuidAttribute>()).ToFin(Fault.Of(RhinoReason.Missing, product))
                from id in parseGuid(declared.Value).ToFin(Fault.Of(RhinoReason.Invalid, product))
                from session in Try.lift(() => {
                    RasmRhinoSession* opened = null;
                    return NativeMethods.rasm_rhino_open(NativeMethods.InterfaceDigest, id, &opened).ToFin(product, (nint)opened);
                }).Run()
                select new NativeSession { handle = session },
            var product => Fault.Of(RhinoReason.Unsupported, product),
        };

    protected override bool ReleaseHandle() {
        NativeMethods.rasm_rhino_close((RasmRhinoSession*)handle);
        return true;
    }

    // --- [CALLS]

    public Fin<TResult> Invoke<T, TResult>(Entry<T> entry, Func<RasmRhinoStatus, T, Fin<TResult>> answer) where T : unmanaged {
        T value = default;
        bool referenced = false;
        try {
            DangerousAddRef(ref referenced);
            return answer(entry((RasmRhinoSession*)handle, &value), value);
        } catch (ObjectDisposedException) when (!referenced) {
            return answer(RasmRhinoStatus.Missing, value);
        } finally {
            if (referenced) DangerousRelease();
        }
    }

    public IO<TResult> Call<T, TResult>(Entry<T> entry, Func<RasmRhinoStatus, T, Fin<TResult>> answer) where T : unmanaged =>
        IO.lift(() => Invoke(entry, answer)).OnUiThread();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Native {

    // --- [STATUS]

    extension(RasmRhinoStatus status) {
        public Fin<T> ToFin<T>(object subject, T value) =>
            status switch {
                RasmRhinoStatus.Done => value,
                RasmRhinoStatus.Declined => Fault.Of(RhinoReason.Declined, subject),
                RasmRhinoStatus.Missing => Fault.Of(RhinoReason.Missing, subject),
                RasmRhinoStatus.Invalid => Fault.Of(RhinoReason.Invalid, subject),
                RasmRhinoStatus.OutOfRange => Fault.Of(RhinoReason.OutOfRange, subject),
                RasmRhinoStatus.Mismatched => Fault.Of(RhinoReason.Mismatched, subject),
                RasmRhinoStatus.Unsupported => Fault.Of(RhinoReason.Unsupported, subject),
            };
    }

    // --- [CALLS]

    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Call<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => session.Call(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos27.0")]
    public static Fin<T> Invoke<T>(object subject, Entry<T> entry) where T : unmanaged =>
        Session.Native.Bind(session => session.Invoke(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos27.0")]
    public static IO<Option<T>> Find<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => session.Call(entry, Fin<Option<T>> (status, value) => status is RasmRhinoStatus.Declined ? Option<T>.None : status.ToFin(subject, Some(value))));

    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Made<T>(object subject, Entry<nint> entry, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase =>
        IO.lift(static () => Session.Native)
            .Bind(session => session.Call(entry, (status, address) => status.ToFin(subject, address).Map(Interop.CreateFromNativePointer)))
            .Bind(made => Products.Of(() => made, member, line))
            .Bind(held => IO.lift(Conversions.Cast<T>(held, subject)));

    [SupportedOSPlatform("macos27.0")]
    public static IO<RasmRhinoHandle> Acquire(object subject, Entry<RasmRhinoHandle> add) =>
        IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            session.Call(add, (status, handle) => status.ToFin(subject, handle)),
            handle => session.Call<Unit, Unit>((native, _) => NativeMethods.rasm_rhino_release(native, handle), (status, _) => status is RasmRhinoStatus.Missing ? unit : status.ToFin(subject, unit))));

    [SupportedOSPlatform("macos27.0")]
    public static IO<RasmRhinoHandle> Register<TContext>(object subject, TContext context, Registration register) where TContext : class =>
        Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            RasmRhinoStatus? status = null;
            try {
                status = register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
                return status.Value;
            } finally {
                if (status is not RasmRhinoStatus.Done)
                    Free(held);
            }
        });

    // --- [CALLBACKS]

    [SupportedOSPlatform("macos27.0")]
    public static RasmRhinoStatus Dispatch<TContext>(void* context, Func<TContext, Fin<RasmRhinoStatus>> on, [CallerMemberName] string member = "") where TContext : class =>
        Session.Run(
            Fin<RasmRhinoStatus> () => GCHandle<object>.FromIntPtr((nint)context).Target switch {
                TContext held => on(held),
                _ => Fault.Of(RhinoReason.Mismatched, typeof(TContext)),
            },
            RasmRhinoStatus.Declined,
            member);

    [SupportedOSPlatform("macos27.0")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context) => Session.Run(IO.lift(() => Free(GCHandle<object>.FromIntPtr((nint)context))));

    private static void Free(GCHandle<object> context) {
        using GCHandle<object> held = context;
        if (held.Target is IDisposable owned)
            owned.Dispose();
    }
}
