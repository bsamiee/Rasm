using Grasshopper2.Framework;
using Grasshopper2.UI;
using Rasm.Storage.Files;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Framework;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PluginChange(string Location, Plugins State, LoadState Stage);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PluginCatalog {

    // --- [EVENTS]

    public static HostEvent<PluginChange> PluginScoped { get; } = Change(
        static handler => PluginServer.PluginScoped += handler,
        static handler => PluginServer.PluginScoped -= handler,
        nameof(PluginServer.PluginScoped));

    public static HostEvent<PluginChange> PluginForgotten { get; } = Change(
        static handler => PluginServer.PluginForgotten += handler,
        static handler => PluginServer.PluginForgotten -= handler,
        nameof(PluginServer.PluginForgotten));

    public static HostEvent<PluginChange> PluginLoading { get; } = Change(
        static handler => PluginServer.PluginLoading += handler,
        static handler => PluginServer.PluginLoading -= handler,
        nameof(PluginServer.PluginLoading));

    public static HostEvent<PluginChange> PluginLoaded { get; } = Change(
        static handler => PluginServer.PluginLoaded += handler,
        static handler => PluginServer.PluginLoaded -= handler,
        nameof(PluginServer.PluginLoaded));

    public static HostEvent<PluginChange> PluginFailed { get; } = Change(
        static handler => PluginServer.PluginFailed += handler,
        static handler => PluginServer.PluginFailed -= handler,
        nameof(PluginServer.PluginFailed));

    public static HostEvent<PluginChange> PluginRemoved { get; } = Change(
        static handler => PluginServer.PluginRemoved += handler,
        static handler => PluginServer.PluginRemoved -= handler,
        nameof(PluginServer.PluginRemoved));

    // --- [STATE]

    public static IO<(Plugins State, LoadState Stage)> Snapshot => IO.lift(static () => (PluginServer.State, PluginServer.LoadState)).OnMainThread;

    public static IO<bool> IsLoading => IO.lift(static () => PluginServer.IsLoading).OnMainThread;

    public static IO<LoadState> Stage => IO.lift(static () => PluginServer.LoadState).OnMainThread;

    public static IO<Option<Plugin>> FindPlugin(Guid id)
        => IO.lift(() => toSeq(PluginServer.State.LoadedPlugins).Find(plugin => plugin.Id == id)).OnMainThread;

    public static IO<Option<FailureInfo>> FindFailure(string location) => IO.lift(() => Optional(PluginServer.State.FindFailureInfo(location))).OnMainThread;

    // --- [MUTATIONS]

    public static IO<Unit> InstallCustom(FilePath path)
        => IO.lift(Fin<Unit> () => {
            FailureKind kind = PluginServer.InstallCustomPlugin(path.To());
            return kind switch {
                FailureKind.None => unit,
                FailureKind.MissingFile => Fault.Of(RhinoReason.Missing, (path, kind)),
                FailureKind.AlreadyScoped or FailureKind.AlreadyLoaded or FailureKind.ConflictingPluginId => Fault.Of(RhinoReason.Taken, (path, kind)),
                FailureKind.NotYetScoped or FailureKind.AlreadyFailed or FailureKind.NoFileAccess or FailureKind.AssemblyNull
                    or FailureKind.ReflectionOnly or FailureKind.MissingManifest or FailureKind.MissingGrasshopperReference
                    or FailureKind.MissingPluginClass or FailureKind.NotAGrasshopperPlugin or FailureKind.ExceptedPluginInfo
                    or FailureKind.ExceptedTypeHarvest or FailureKind.VersioningMismatch or FailureKind.ExpiredLicense
                    or FailureKind.LoadAborted or FailureKind.WrongRuntime => Fault.Of(RhinoReason.Declined, (path, kind)),
            };
        }).OnMainThread;

    public static IO<Option<string>> DescribeUninstall(Guid id)
        => FindPlugin(id).Map(static plugin => plugin.Bind(static found => Optional(PluginServer.DescribeUninstall(found.Location)))).OnMainThread;

    public static IO<(string Location, string Report)> Uninstall(Guid id)
        => (from known in FindPlugin(id)
            from plugin in IO.lift(known.ToFin(Fault.Of(RhinoReason.Missing, id)))
            from result in IO.lift(() => Fault.Unless(PluginServer.UninstallPlugin(plugin.Location, out string report),
                RhinoReason.Declined, (id, plugin.Location, report)).Map(_ => report))
            select (plugin.Location, result)).OnMainThread;

    public static IO<bool> Remove(FilePath path)
        => IO.lift(() => PluginServer.RemovePlugin(path.To())).OnMainThread;

    public static IO<int> ScopeCustom() => IO.lift(PluginServer.ScopeCustomPlugins).OnMainThread;

    // --- [EDITOR]

    public static IO<Editor> ShowEditor(bool createVisible, Option<string> layoutRules = default)
        => Readiness.Attainable(LoadState.Editor).Bind(attainable => attainable
            ? Readiness.Reached(LoadState.Plugins) >> IO.lift(() => {
                Editor.ShowEditor(createVisible, layoutRules.ValueUnsafe());
                return Conversions.Required(Editor.Instance, subject: nameof(Editor));
            }).OnMainThread
            : IO.fail<Editor>(Fault.Of(RhinoReason.Unavailable, nameof(Editor))));

    // --- [CONVERSIONS]

    private static HostEvent<PluginChange> Change(Action<EventHandler<PluginEventArgs>> add, Action<EventHandler<PluginEventArgs>> remove, string label)
        => HostEvent.Of<PluginEventArgs>(add, remove, label)
            .Choose(static args => Some(new PluginChange(args.Location, args.State, PluginServer.LoadState)));
}

public static class FleetingPackages {
    public static HostEvent<Seq<FleetingPlugin>> Changed { get; } = HostEvent.Of<EventHandler, Seq<FleetingPlugin>>(
        static handler => FleetingPlugins.Changed += handler, static handler => FleetingPlugins.Changed -= handler,
        static deliver => (_, _) => deliver(toSeq(FleetingPlugins.All).Strict()));

    public static IO<Seq<FleetingPlugin>> All => IO.lift(static () => toSeq(FleetingPlugins.All).Strict()).OnMainThread;

    public static IO<bool> Any => IO.lift(static () => FleetingPlugins.Any).OnMainThread;

    public static IO<bool> IsFleeting(Guid plugin) => IO.lift(() => FleetingPlugins.IsFleeting(plugin)).OnMainThread;

    public static IO<bool> IsFleetingLocation(FilePath path) => IO.lift(() => FleetingPlugins.IsFleetingLocation(path.To())).OnMainThread;

    // --- [MUTATIONS]

    public static IO<Unit> Promote(Guid plugin)
        => IO.lift(() => Fault.Unless(FleetingPlugins.Promote(plugin), RhinoReason.Missing, plugin)).OnMainThread;

    public static IO<bool> ScheduleRemoval(FolderPath versionFolder)
        => IO.lift(() => FleetingPlugins.ScheduleRemoval(versionFolder.To())).OnMainThread;

    public static IO<(int Removed, int Retained)> ReconcileLedger => IO.lift(FleetingPlugins.ReconcileLedger).OnMainThread;

    public static IO<Unit> FlushOnShutdown => IO.lift(static () => { FleetingPlugins.FlushOnShutdown(); }).OnMainThread;
}
