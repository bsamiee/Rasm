using System.Reflection;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Rasm.Data.Files;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Framework;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LoadedPlugin(string Location, Plugin Plugin, Assembly Assembly);

public sealed record PluginFailure(string Location, FailureKind Kind, string Reason, Option<Exception> Cause);

public sealed record PluginSnapshot(
    Seq<LoadedPlugin> Loaded,
    Seq<Assembly> LoadedAssemblies,
    Seq<PluginFailure> Failures,
    Seq<string> ScopedLocations,
    double LoadingProgress,
    LoadState LoadState);

public sealed record PluginChange(string Location, PluginSnapshot State);

public sealed record UninstallOutcome(string Location, string Report);

public sealed record FleetingPackage(Guid Id, string PackageName, string VersionFolder, Option<Plugin> Plugin);

public sealed record LedgerReconciliation(int Removed, int Retained);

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

    public static HostEvent<LoadState> LoadStateChanged { get; } = Readiness.Changed;

    // --- [STATE]

    public static IO<PluginSnapshot> Snapshot => IO.lift(static () => Of(PluginServer.State, PluginServer.LoadState)).OnMainThread;

    public static IO<bool> IsLoading => IO.lift(static () => PluginServer.IsLoading).OnMainThread;

    public static IO<LoadState> Stage => IO.lift(static () => PluginServer.LoadState).OnMainThread;

    public static IO<Option<Plugin>> FindPlugin(Guid id)
        => IO.lift(() => toSeq(PluginServer.State.LoadedPlugins).Find(plugin => plugin.Id == id)).OnMainThread;

    public static IO<Option<PluginFailure>> FindFailure(string location)
        => IO.lift(() => Optional(PluginServer.State.FindFailureInfo(location))
                .Filter(static info => info.Kind is not FailureKind.None)
                .Map(static info => new PluginFailure(info.Location, info.Kind, info.Reason, Optional(info.Exception)))
            || toSeq(PluginServer.State.Failures)
                .Find(entry => string.Equals(entry.location, location, StringComparison.OrdinalIgnoreCase))
                .Map(static entry => new PluginFailure(entry.location, entry.info.Kind, entry.info.Reason, Optional(entry.info.Exception))))
            .OnMainThread;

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
        => IO.lift(() => toSeq(PluginServer.State.LoadedPlugins)
                .Find(plugin => plugin.Id == id)
                .Bind(static plugin => Optional(PluginServer.DescribeUninstall(plugin.Location))))
            .OnMainThread;

    public static IO<UninstallOutcome> Uninstall(Guid id)
        => IO.lift(() => toSeq(PluginServer.State.LoadedPlugins)
                .Find(plugin => plugin.Id == id)
                .ToFin(Fault.Of(RhinoReason.Missing, id))
                .Bind<UninstallOutcome>(plugin => PluginServer.UninstallPlugin(plugin.Location, out string report)
                    ? new UninstallOutcome(plugin.Location, report)
                    : Fault.Of(RhinoReason.Declined, (id, plugin.Location, report))))
            .OnMainThread;

    public static IO<Unit> Remove(FilePath path)
        => IO.lift(() => { PluginServer.RemovePlugin(path.To()); }).OnMainThread;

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
            .Choose(static args => Some(new PluginChange(args.Location, Of(args.State, PluginServer.LoadState))));

    private static PluginSnapshot Of(Plugins state, LoadState loadState)
        => new(
            toSeq(state.LoadedPlugins).Map(static plugin => new LoadedPlugin(plugin.Location, plugin, plugin.Assembly)).Strict(),
            toSeq(state.LoadedAssemblies).Strict(),
            toSeq(state.Failures).Map(static entry => new PluginFailure(entry.location, entry.info.Kind, entry.info.Reason, Optional(entry.info.Exception))).Strict(),
            toSeq(state.ScopedLocations).Strict(),
            state.LoadingProgress,
            loadState);
}

public static class FleetingPackages {

    // --- [EVENTS]

    public static HostEvent<Unit> Changed { get; } = new(nameof(FleetingPlugins.Changed), static deliver => Scopes.Acquired(IO.lift(() => {
        Atom<bool> live = Atom(value: true);
        void Handle(object? _, EventArgs __)
            => ignore(Try.lift(() => Conversions.Present(live.Value, unit).Iter(deliver))
                .Run().IfFail(static error => Session.Failed(error, nameof(FleetingPlugins.Changed))));
        FleetingPlugins.Changed += Handle;
        Action release = () => FleetingPlugins.Changed -= Handle;
        return (Live: live, Release: release);
    }), static held => IO.lift(() => {
        held.Live.Swap(static _ => false);
        held.Release();
    })).Map(unit));

    // --- [QUERIES]

    public static IO<Seq<FleetingPackage>> All
        => IO.lift(static () => toSeq(FleetingPlugins.All)
                .Map(static item => new FleetingPackage(item.Id, item.PackageName, item.VersionFolder, Optional(item.Plugin)))
                .Strict())
            .OnMainThread;

    public static IO<bool> Any => IO.lift(static () => FleetingPlugins.Any).OnMainThread;

    public static IO<bool> IsFleeting(Guid plugin) => IO.lift(() => FleetingPlugins.IsFleeting(plugin)).OnMainThread;

    public static IO<bool> IsFleetingLocation(FilePath path) => IO.lift(() => FleetingPlugins.IsFleetingLocation(path.To())).OnMainThread;

    // --- [MUTATIONS]

    public static IO<Unit> Promote(Guid plugin) => PluginRestore.Keep(plugin);

    public static IO<bool> ScheduleRemoval(FolderPath versionFolder)
        => IO.lift(() => FleetingPlugins.ScheduleRemoval(versionFolder.To())).OnMainThread;

    public static IO<LedgerReconciliation> ReconcileLedger
        => IO.lift(static () => {
            (int removed, int retained) = FleetingPlugins.ReconcileLedger();
            return new LedgerReconciliation(removed, retained);
        }).OnMainThread;

    public static IO<Unit> FlushOnShutdown => IO.lift(static () => { FleetingPlugins.FlushOnShutdown(); }).OnMainThread;
}
