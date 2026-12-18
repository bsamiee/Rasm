using System.Reflection;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostLifecycle {

    // --- [STATE]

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

    public static HostEvent<EventArgs> RdkUnloading { get; } =
        HostEvent.Of<EventHandler, EventArgs>(
            static handler => RhinoApp.RdkPlugInUnloading += handler,
            static handler => RhinoApp.RdkPlugInUnloading -= handler,
            static deliver => (_, args) => deliver(args));

    public static HostEvent<PlugIn.UnknownUserDataEventArgs> UnknownUserData { get; } =
        HostEvent.Of<PlugIn.UnknownUserDataEventArgs>(
            static handler => PlugIn.UnknownUserData += handler,
            static handler => PlugIn.UnknownUserData -= handler);

    // --- [LIFECYCLE]

    public static IO<bool> Unattended => IO.lift(static () => RhinoApp.IsRunningUnattended);

    public static IO<Unit> RegisterShutdownGuard(IDisposable guard) => IO.lift(() => HostUtils.RegisterStaticIDisposable(guard));

    public static IO<Unit> WhenInitialized(IO<Unit> work)
        => IO.lift(static () => RhinoApp.IsRunningUnattended || s_initialized.Value || RhinoDoc.OpenDocuments(includeHeadless: false).Length > 0)
            .Bind(ready => ready
                ? work
                : from scope in IO.env
                  from pending in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
                  from once in atomIO((Done: false, Claimed: false))
                  from watched in Scopes.Replace(pending, Initialized.Within(_ =>
                      from claimed in once.SwapIO(static state => state.Done ? (true, false) : (true, true))
                      from executed in when(claimed.Claimed,
                          s_initialized.SwapIO(static _ => true).Map(unit)
                          >> Scopes.Clear(pending)
                          >> work.Scoped(Some(scope))).As()
                      select unit, Delivery.Posted))
                  select unit)
            .Scoped()
            .OnMainThread;

    // --- [PATHS]

    public static Fin<FolderPath> PackageFolder()
        => (Session.PlugIn.Bind(static plugIn => FolderOf(plugIn.Assembly)) | Session.Assembly.Bind(FolderOf))
            .Bind(static folder => string.Equals(Path.GetFileName(folder.To()), "lib", StringComparison.OrdinalIgnoreCase)
                ? Conversions.Required(Path.GetDirectoryName(folder.To()), subject: folder).Bind(FolderPath.From)
                : folder);

    public static Fin<FolderPath> SettingsDirectory()
        => Session.PlugIn.Bind(static plugIn => Conversions.Present(plugIn.SettingsDirectory).ToFin(Fault.Of(RhinoReason.Missing, plugIn)).Bind(FolderPath.From));

    private static Fin<FolderPath> FolderOf(Assembly assembly) => FilePath.From(assembly.Location).Map(static file => file.Folder);
}
