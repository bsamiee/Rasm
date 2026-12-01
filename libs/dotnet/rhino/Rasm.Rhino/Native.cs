using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

internal unsafe delegate RasmRhinoStatus Entry<T>(RasmRhinoSession* session, T* value) where T : unmanaged;

internal unsafe delegate RasmRhinoStatus Registration<THandle>(RasmRhinoSession* session, void* context, THandle* handle) where THandle : unmanaged;

internal unsafe delegate RasmRhinoStatus Removal<THandle>(RasmRhinoSession* session, THandle handle) where THandle : unmanaged;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class NativeSession {

    // --- [LIFECYCLE]

    private NativeSession(nint session) => Value = (RasmRhinoSession*)session;

    public RasmRhinoSession* Value { get; }

    public static Fin<NativeSession> Open(Either<Skin, PlugIn> host) =>
        host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly switch {
            var product when OperatingSystem.IsMacOSVersionAtLeast(27) =>
                from declared in Optional(product.GetCustomAttribute<GuidAttribute>()).ToFin(Fault.Of(RhinoReason.Missing, product))
                from id in parseGuid(declared.Value).ToFin(Fault.Of(RhinoReason.Invalid, product))
                from session in Try.lift(() => {
                    RasmRhinoSession* opened = null;
                    return NativeMethods.rasm_rhino_open(NativeMethods.RASM_RHINO_ABI, id, &opened).ToFin(product, (nint)opened);
                }).Run()
                select new NativeSession(session),
            var product => Fault.Of(RhinoReason.Unsupported, product),
        };

    // --- [CALLS]

    public IO<TResult> Call<T, TResult>(Entry<T> entry, Func<RasmRhinoStatus, T, Fin<TResult>> answer) where T : unmanaged =>
        IO.lift(() => {
            T value = default;
            RasmRhinoStatus status = entry(Value, &value);
            return answer(status, value);
        }).OnUiThread();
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
                RasmRhinoStatus.Outside => Fault.Of(RhinoReason.Outside, subject),
                RasmRhinoStatus.Mismatched => Fault.Of(RhinoReason.Mismatched, subject),
                RasmRhinoStatus.Unsupported => Fault.Of(RhinoReason.Unsupported, subject),
            };
    }

    // --- [CALLS]

    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Call<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => session.Call(entry, (status, value) => status.ToFin(subject, value)));

    [SupportedOSPlatform("macos27.0")]
    public static IO<Option<T>> Find<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => session.Call(entry, Fin<Option<T>> (status, value) => status switch {
            RasmRhinoStatus.Declined => Option<T>.None,
            RasmRhinoStatus.Done or RasmRhinoStatus.Missing or RasmRhinoStatus.Invalid or RasmRhinoStatus.Outside or RasmRhinoStatus.Mismatched or RasmRhinoStatus.Unsupported =>
                status.ToFin(subject, Some(value)),
        }));

    [SupportedOSPlatform("macos27.0")]
    public static IO<THandle> Acquire<THandle>(object subject, Entry<THandle> add, Removal<THandle> remove) where THandle : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            session.Call(add, (status, value) => status.ToFin(subject, value)),
            handle => session.Call<Unit, Unit>((native, _) => remove(native, handle), (status, _) => status is RasmRhinoStatus.Missing ? unit : status.ToFin(subject, unit))));

    [SupportedOSPlatform("macos27.0")]
    public static IO<THandle> Register<TContext, THandle>(object subject, TContext context, Registration<THandle> register, Removal<THandle> remove)
        where TContext : class where THandle : unmanaged =>
        Acquire(subject, (session, handle) => {
            GCHandle<object> held = new(context);
            RasmRhinoStatus? status = null;
            try {
                status = register(session, (void*)GCHandle<object>.ToIntPtr(held), handle);
                return status.Value;
            } finally {
                if (status is not RasmRhinoStatus.Done)
                    held.Dispose();
            }
        }, remove);

    // --- [CALLBACKS]

    [SupportedOSPlatform("macos27.0")]
    public static RasmRhinoStatus Dispatch<TContext>(void* context, Func<TContext, IO<RasmRhinoStatus>> on, [CallerMemberName] string member = "") where TContext : class =>
        Session.Run(
            IO.lift(Fin<TContext> () => GCHandle<object>.FromIntPtr((nint)context).Target switch {
                TContext held => held,
                _ => Fault.Of(RhinoReason.Mismatched, typeof(TContext)),
            }).Bind(on),
            RasmRhinoStatus.Declined,
            member);

    [SupportedOSPlatform("macos27.0")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context) => Session.Run(IO.lift(() => GCHandle<object>.FromIntPtr((nint)context).Dispose()));
}
