using System.Collections.Generic;
using Grasshopper2.Components.Standard;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PluginEvent { Scoped, Forgotten, Loading, Loaded, Failed, Removed, Stage, Fleeting }

public sealed record PluginChange(PluginEvent Event, Option<string> Location, Plugins State, LoadState Stage);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InstalledPlugins {

    // --- [EVENTS]

    public static HostEvent<PluginChange> Changed { get; } =
        Located(PluginEvent.Scoped, static handler => PluginServer.PluginScoped += handler, static handler => PluginServer.PluginScoped -= handler)
        + Located(PluginEvent.Forgotten, static handler => PluginServer.PluginForgotten += handler, static handler => PluginServer.PluginForgotten -= handler)
        + Located(PluginEvent.Loading, static handler => PluginServer.PluginLoading += handler, static handler => PluginServer.PluginLoading -= handler)
        + Located(PluginEvent.Loaded, static handler => PluginServer.PluginLoaded += handler, static handler => PluginServer.PluginLoaded -= handler)
        + Located(PluginEvent.Failed, static handler => PluginServer.PluginFailed += handler, static handler => PluginServer.PluginFailed -= handler)
        + Located(PluginEvent.Removed, static handler => PluginServer.PluginRemoved += handler, static handler => PluginServer.PluginRemoved -= handler)
        + Raised(PluginEvent.Stage, static handler => PluginServer.LoadStateChanged += handler, static handler => PluginServer.LoadStateChanged -= handler)
        + Raised(PluginEvent.Fleeting, static handler => FleetingPlugins.Changed += handler, static handler => FleetingPlugins.Changed -= handler);

    private static HostEvent<PluginChange> Located(PluginEvent kind, Action<EventHandler<PluginEventArgs>> add, Action<EventHandler<PluginEventArgs>> remove)
        => HostEvent.Of(add, remove, kind.ToString()).Choose(args => Some(new PluginChange(kind, Some(args.Location), args.State, PluginServer.LoadState)));

    private static HostEvent<PluginChange> Raised(PluginEvent kind, Action<EventHandler> add, Action<EventHandler> remove)
        => HostEvent.Of<EventHandler, PluginChange>(add, remove,
            deliver => (_, _) => deliver(new PluginChange(kind, None, PluginServer.State, PluginServer.LoadState)), kind.ToString());

    // --- [READINESS]

    public static IO<bool> Attainable(LoadState stage)
        => IO.lift(() => Conversions.Known(stage).Map(static known => known <= LoadState.Plugins || !RhinoApp.IsRunningHeadless));

    public static IO<Unit> Reached(LoadState stage)
        => from requested in IO.lift(() => Conversions.Known(stage))
           from current in IO.lift(static () => PluginServer.LoadState)
           from reached in current >= requested
               ? unitIO
               : Attainable(requested).Bind(attainable => attainable
                   ? Awaited(requested)
                   : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, (requested, current))))
           select unit;

    private static IO<Unit> Awaited(LoadState requested)
        => (from signal in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from watched in Changed.Subscribe(change => ignore(change.Stage >= requested && signal.TrySetResult()))
            from start in IO.lift(() => requested <= LoadState.Plugins && PluginServer.LoadState < requested && !PluginServer.IsLoading).OnMainThread
            from loaded in when(start,
                from unloaded in IO.lift(static () => PluginServer.LoadState is LoadState.None)
                from booted in when(unloaded, InstalledPlugIns.Load(Grasshopper2.Folders.GrasshopperPluginId, new LoadOptions()).Map(unit)).As()
                from result in IO.lift(PluginServer.LoadAllScopedPlugins)
                from ready in IO.lift(() => Fault.Unless(PluginServer.LoadState >= requested, RhinoReason.Unavailable, (requested, PluginServer.LoadState, result)))
                select unit).As().OnMainThread
            from done in IO.lift(() => PluginServer.LoadState >= requested)
            from reached in unless(done, Session.Waited(token => signal.Task.WaitAsync(token).ToUnit())).As()
            select unit).Bracket();

    // --- [FILES]

    public static IO<Unit> Install(FilePath path)
        => IO.lift(Fin<Unit> () => PluginServer.InstallCustomPlugin(path.To()) switch {
            FailureKind.None => unit,
            FailureKind.MissingFile and var kind => Fault.Of(RhinoReason.Missing, (path, kind)),
            (FailureKind.AlreadyScoped or FailureKind.AlreadyLoaded or FailureKind.ConflictingPluginId) and var kind => Fault.Of(RhinoReason.Taken, (path, kind)),
            (FailureKind.NotYetScoped or FailureKind.AlreadyFailed or FailureKind.NoFileAccess or FailureKind.AssemblyNull
                or FailureKind.ReflectionOnly or FailureKind.MissingManifest or FailureKind.MissingGrasshopperReference
                or FailureKind.MissingPluginClass or FailureKind.NotAGrasshopperPlugin or FailureKind.ExceptedPluginInfo
                or FailureKind.ExceptedTypeHarvest or FailureKind.VersioningMismatch or FailureKind.ExpiredLicense
                or FailureKind.LoadAborted or FailureKind.WrongRuntime) and var kind => Fault.Of(RhinoReason.Declined, (path, kind)),
        }).OnMainThread;

    public static IO<string> Uninstall(Guid id)
        => IO.lift(() => toSeq(PluginServer.State.LoadedPlugins).Find(plugin => plugin.Id == id).ToFin(Fault.Of(RhinoReason.Missing, id))
            .Bind(plugin => Fault.Unless(PluginServer.UninstallPlugin(plugin.Location, out string report), RhinoReason.Declined, (id, plugin.Location, report))
                .Map(_ => report))).OnMainThread;

    // --- [REQUIREMENTS]

    extension(Document document) {
        public IO<PluginRequirements> Requirements(bool selectedOnly = false) {
            static IEnumerable<Document> Nested(Document holder, bool selectedOnly)
                => holder.Objects.Forwards.Where(member => !selectedOnly || member.Selected).OfType<Cluster>()
                    .Select(static cluster => cluster.InnerDocument).OfType<Document>().SelectMany(static inner => Nested(inner, selectedOnly: false).Prepend(inner));

            return IO.lift(() => Combined(toSeq(PluginRequirements.FromDocument(document, selectedOnly).All
                .Concat(Nested(document, selectedOnly).SelectMany(static inner => PluginRequirements.FromDocument(inner, selectedOnly: false).All))))).OnMainThread;
        }

        public IO<(Seq<Fin<RestoreReport>> Packages, int Objects)> RestorePlugins(bool fleeting = false, Option<IProgress<string>> log = default)
            => from required in document.Requirements()
               from packages in required.Restore(fleeting, log)
               from restored in document.Exclusively(IO.lift(() => document.Methods.RestorePlaceholders()).OnMainThread.Uninterrupted)
               select (packages, restored);
    }

    internal static PluginRequirements Combined(Seq<PluginRequirement> rows) {
        ILookup<Guid, PluginRequirement> same = rows.ToLookup(static row => row.Id);
        return new([.. rows.DistinctBy(static row => row.Id).Select(first => new PluginRequirement(
            first.Id, first.Name, first.Version, first.Core, [.. same[first.Id].SelectMany(static row => row.Objects).Distinct()]))]);
    }

    // --- [RESTORE]

    extension(PluginRequirement requirement) {
        public IO<PackageOffer> Offered => Session.Waited(token => Task.Run(() => PackageRestore.Offer(requirement), token));
    }

    extension(PluginRequirements required) {
        public IO<Seq<Fin<RestoreReport>>> Restore(bool fleeting = false, Option<IProgress<string>> log = default)
            => from intact in IO.lift(Fin<Unit> () => toSeq(required.Missing).Filter(static requirement => requirement.Core) switch {
                   { IsEmpty: true } => unit,
                var damaged => Error.Many(damaged.Map<Error>(static requirement => Fault.Of(RhinoReason.Unavailable, (requirement.Id, requirement.Name, requirement.Version)))),
            })
               from reports in required.Restorable.MapM(requirement =>
                   Restored(requirement, fleeting, log).Map<Fin<RestoreReport>>(static report => report)
                       | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<RestoreReport>(error))))
               select reports;
    }

    private static IO<RestoreReport> Restored(PluginRequirement requirement, bool fleeting, Option<IProgress<string>> log)
        => from offer in requirement.Offered
           from available in IO.lift(() => Fault.Unless(offer.IsAvailable, RhinoReason.Unavailable, (requirement.Id, offer.PackageName, offer.Obstacle)))
           from report in Session.Waited(token => Task.Run(() => PackageRestore.Restore(offer, fleeting, log.ValueUnsafe()), token))
           from restored in IO.lift(() => Fault.Unless(report.Success, RhinoReason.Unavailable, (requirement.Id, report.Outcome, report.Detail)))
           select report;
}
