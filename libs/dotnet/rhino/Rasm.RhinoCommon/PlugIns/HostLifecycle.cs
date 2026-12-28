using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostLifecycle {
    private static readonly Atom<bool> s_initialized = Atom(value: false);

    // --- [EVENTS]

    public static HostEvent<Unit> Initialized { get; } =
        HostEvent.Of<EventHandler, EventArgs>(
            static handler => RhinoApp.Initialized += handler,
            static handler => RhinoApp.Initialized -= handler,
            static deliver => (_, args) => deliver(args)).Signal();

    public static HostEvent<Unit> Closing { get; } =
        HostEvent.Of<EventHandler, EventArgs>(
            static handler => RhinoApp.Closing += handler,
            static handler => RhinoApp.Closing -= handler,
            static deliver => (_, args) => deliver(args)).Signal();

    public static HostEvent<PlugIn.UnknownUserDataEventArgs> UnknownUserData { get; } =
        HostEvent.Of<PlugIn.UnknownUserDataEventArgs>(
            static handler => PlugIn.UnknownUserData += handler,
            static handler => PlugIn.UnknownUserData -= handler);

    // --- [LIFECYCLE]

    public static IO<bool> Unattended => IO.lift(static () => RhinoApp.IsRunningUnattended);

    public static IO<Unit> Interactive => Unattended.Bind(static unattended => unattended ? IO.fail<Unit>(Errors.Cancelled) : unitIO);

    public static IO<Unit> RegisterShutdownGuard(IDisposable guard) => IO.lift(() => HostUtils.RegisterStaticIDisposable(guard));

    public static IO<Unit> WhenInitialized(IO<Unit> work)
        => IO.lift(static () => RhinoApp.IsRunningUnattended || s_initialized.Value || RhinoDoc.OpenDocuments(includeHeadless: false).Length > 0)
            .Bind(ready => ready
                ? work
                : from scope in IO.env
                  let pending = Ref(Option<Owned<Unit>>.None)
                  from watched in Scopes.Replace(pending, Initialized.Within(_ =>
                      pending.Exchange(static _ => None).Bind(waiting => waiting.Traverse(held =>
                          s_initialized.SwapIO(static _ => true).Map(unit) >> held.Release >> work.Scoped(Some(scope))).As().Map(unit)), Delivery.Posted))
                  select unit)
            .Scoped()
            .OnMainThread;
}
