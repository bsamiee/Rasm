using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rhino.PlugIns;
using Rhino.Runtime;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]

namespace Rasm.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

internal unsafe delegate RasmRhinoStatus Entry<T>(RasmRhinoSession* session, T* value) where T : unmanaged;

internal unsafe delegate RasmRhinoStatus Registration<THandle>(RasmRhinoSession* session, void* context, THandle* handle) where THandle : unmanaged;

internal unsafe delegate RasmRhinoStatus Removal<THandle>(RasmRhinoSession* session, THandle handle) where THandle : unmanaged;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class NativeSession {

    // --- [LIFECYCLE]

    static NativeSession() =>
        NativeLibrary.SetDllImportResolver(typeof(NativeSession).Assembly, static (name, assembly, _) =>
            NativeLibrary.TryLoad(name, assembly, DllImportSearchPath.AssemblyDirectory, out nint library) ? library : 0);

    private NativeSession(nint session) => Value = (RasmRhinoSession*)session;

    public RasmRhinoSession* Value { get; }

    public static Fin<NativeSession> Open(Guid product) =>
        Try.lift(() => {
            RasmRhinoSession* opened = null;
            return NativeMethods.rasm_rhino_open(NativeMethods.RASM_RHINO_ABI, product, &opened).ToFin(product, (nint)opened);
        }).Run().Map(static session => new NativeSession(session));

    // --- [CALLS]

    public Fin<TResult> Call<T, TResult>(Entry<T> entry, Func<RasmRhinoStatus, T, Fin<TResult>> answer) where T : unmanaged {
        T value = default;
        RasmRhinoStatus status = entry(Value, &value);
        return answer(status, value);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Sdk {

    // --- [SESSION]

    public static Fin<NativeSession> Open(Either<Skin, PlugIn> host) =>
        host.Match(Left: static skin => skin.GetType(), Right: static plugIn => plugIn.GetType()).Assembly switch {
            var product => OperatingSystem.IsMacOSVersionAtLeast(27)
                ? Optional(product.GetCustomAttribute<GuidAttribute>()).ToFin(Fault.Of(RhinoReason.Missing, product)).Map(static held => new Guid(held.Value)).Bind(NativeSession.Open)
                : Fault.Of(RhinoReason.Unsupported, product),
        };

    public static IO<Unit> Close(Fin<NativeSession> session) =>
        IO.lift(() => OperatingSystem.IsMacOSVersionAtLeast(27) ? session.Iter(static held => NativeMethods.rasm_rhino_close(held.Value)) : unit);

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
        IO.lift(() => Session.Native.Bind(session => session.Call(entry, (status, value) => status.ToFin(subject, value))));

    [SupportedOSPlatform("macos27.0")]
    public static IO<Option<T>> Find<T>(object subject, Entry<T> entry) where T : unmanaged =>
        IO.lift(() => Session.Native.Bind(session => session.Call(entry, Fin<Option<T>> (status, value) => status switch {
            RasmRhinoStatus.Declined => Option<T>.None,
            RasmRhinoStatus.Done or RasmRhinoStatus.Missing or RasmRhinoStatus.Invalid or RasmRhinoStatus.Outside or RasmRhinoStatus.Mismatched or RasmRhinoStatus.Unsupported =>
                status.ToFin(subject, Some(value)),
        })));

    [SupportedOSPlatform("macos27.0")]
    public static IO<THandle> Acquire<THandle>(object subject, Entry<THandle> add, Removal<THandle> remove) where THandle : unmanaged =>
        IO.lift(static () => Session.Native).Bind(session => Products.Acquired(
            IO.lift(() => session.Call(add, (status, value) => status.ToFin(subject, value))),
            handle => IO.lift(() => remove(session.Value, handle) switch {
                var status => status is RasmRhinoStatus.Missing ? unit : status.ToFin(subject, unit),
            })));

    [SupportedOSPlatform("macos27.0")]
    public static IO<THandle> Register<TContext, THandle>(object subject, TContext context, Registration<THandle> register, Removal<THandle> remove)
        where TContext : class where THandle : unmanaged =>
        Acquire(subject, (session, handle) => {
            GCHandle<TContext> held = new(context);
            RasmRhinoStatus status = register(session, (void*)GCHandle<TContext>.ToIntPtr(held), handle);
            if (status is not RasmRhinoStatus.Done)
                held.Dispose();
            return status;
        }, remove);

    // --- [CALLBACKS]

    [SupportedOSPlatform("macos27.0")]
    public static RasmRhinoStatus Dispatch<TContext>(void* context, Func<TContext, IO<RasmRhinoStatus>> on, [CallerMemberName] string member = "") where TContext : class =>
        Session.Run(IO.lift(() => GCHandle<TContext>.FromIntPtr((nint)context).Target).Bind(on), RasmRhinoStatus.Declined, member);

    [SupportedOSPlatform("macos27.0")]
    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    public static void Released(void* context) => Session.Run(IO.lift(() => GCHandle.FromIntPtr((nint)context).Free()));
}
