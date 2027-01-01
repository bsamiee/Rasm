using System.Collections.Generic;
using Grasshopper2.Components.Standard;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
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

    internal static HostEvent<LoadState> StageChanged { get; } =
        HostEvent.Of(static handler => PluginServer.LoadStateChanged += handler, static handler => PluginServer.LoadStateChanged -= handler, nameof(PluginEvent.Stage))
            .Choose(static _ => Some(PluginServer.LoadState));

    public static HostEvent<PluginChange> Changed { get; } =
        Located(PluginEvent.Scoped, static handler => PluginServer.PluginScoped += handler, static handler => PluginServer.PluginScoped -= handler)
        + Located(PluginEvent.Forgotten, static handler => PluginServer.PluginForgotten += handler, static handler => PluginServer.PluginForgotten -= handler)
        + Located(PluginEvent.Loading, static handler => PluginServer.PluginLoading += handler, static handler => PluginServer.PluginLoading -= handler)
        + Located(PluginEvent.Loaded, static handler => PluginServer.PluginLoaded += handler, static handler => PluginServer.PluginLoaded -= handler)
        + Located(PluginEvent.Failed, static handler => PluginServer.PluginFailed += handler, static handler => PluginServer.PluginFailed -= handler)
        + Located(PluginEvent.Removed, static handler => PluginServer.PluginRemoved += handler, static handler => PluginServer.PluginRemoved -= handler)
        + StageChanged.Choose(static stage => Some(new PluginChange(PluginEvent.Stage, None, PluginServer.State, stage)))
        + HostEvent.Of(static handler => FleetingPlugins.Changed += handler, static handler => FleetingPlugins.Changed -= handler, nameof(PluginEvent.Fleeting))
            .Choose(static _ => Some(new PluginChange(PluginEvent.Fleeting, None, PluginServer.State, PluginServer.LoadState)));

    private static HostEvent<PluginChange> Located(PluginEvent kind, Action<EventHandler<PluginEventArgs>> add, Action<EventHandler<PluginEventArgs>> remove)
        => HostEvent.Of(add, remove, kind.ToString()).Choose(args => Some(new PluginChange(kind, Some(args.Location), args.State, PluginServer.LoadState)));

    // --- [READINESS]

    private static bool CanReach(LoadState stage) => stage <= LoadState.Plugins || !RhinoApp.IsRunningHeadless;

    public static IO<bool> Attainable(LoadState stage)
        => IO.lift(() => Conversions.Known(stage).Map(CanReach));

    public static IO<Unit> Reached(LoadState stage)
        => from requested in IO.lift(() => Conversions.Known(stage))
           from current in IO.lift(static () => PluginServer.LoadState)
           from possible in IO.lift(() => Fault.Unless(current >= requested || CanReach(requested), RhinoReason.Unavailable, (requested, current)))
           from reached in when(current < requested, Awaited(requested)).As()
           select unit;

    private static IO<Unit> Awaited(LoadState requested)
        => (from signal in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from watched in StageChanged.Subscribe(stage => ignore(stage >= requested && signal.TrySetResult()))
            from loaded in when(requested <= LoadState.Plugins,
                (from stage in IO.lift(static () => PluginServer.LoadState)
                 from started in when(stage < requested && !PluginServer.IsLoading,
                     from booted in when(stage is LoadState.None, InstalledPlugIns.Load(Grasshopper2.Folders.GrasshopperPluginId).Map(unit)).As()
                     from result in IO.lift(PluginServer.LoadAllScopedPlugins)
                     from ready in IO.lift(() => Fault.Unless(PluginServer.LoadState >= requested, RhinoReason.Unavailable, (requested, PluginServer.LoadState, result)))
                     select unit).As()
                 select unit).OnMainThread).As()
            from done in IO.lift(() => PluginServer.LoadState >= requested)
            from reached in unless(done, Session.Waited(token => signal.Task.WaitAsync(token).ToUnit())).As()
            select unit).Bracket();

    // --- [FILES]

    public static IO<Unit> Install(FilePath path)
        => IO.lift(Fin<Unit> () => PluginServer.InstallCustomPlugin(path.To()) switch {
            FailureKind.None => unit,
            FailureKind.MissingFile and var kind => Fault.Of(RhinoReason.Missing, (path, kind)),
            (FailureKind.AlreadyScoped or FailureKind.AlreadyLoaded or FailureKind.ConflictingPluginId) and var kind => Fault.Of(RhinoReason.Taken, (path, kind)),
            var kind => Fault.Of(RhinoReason.Declined, (path, kind)),
        }).OnMainThread;

    public static IO<string> Uninstall(Guid id)
        => IO.lift(() => toSeq(PluginServer.State.LoadedPlugins).Find(plugin => plugin.Id == id).ToFin(Fault.Of(RhinoReason.Missing, id))
            .Bind(plugin => Fault.Unless(PluginServer.UninstallPlugin(plugin.Location, out string report), RhinoReason.Declined, (id, plugin.Location, report))
                .Map(_ => report))).OnMainThread;

    // --- [REQUIREMENTS]

    extension(Document document) {
        public IO<PluginRequirements> Requirements(bool selectedOnly = false)
            => IO.lift(() => Combined(PluginRequirements.FromDocument(document, selectedOnly).All.Concat(
                document.NestedDocuments(selectedOnly).SelectMany(static inner => PluginRequirements.FromDocument(inner, selectedOnly: false).All)))).OnMainThread;

        public IO<(Seq<Fin<RestoreReport>> Packages, int Objects)> RestorePlugins(bool fleeting = false, Option<IProgress<string>> log = default, ActionList? actions = null)
            => from required in document.Requirements()
               from packages in required.Restore(fleeting, log)
               from restored in document.Exclusively((
                   from chains in IO.lift(() => toSeq(document.NestedDocuments().Prepend(document)
                       .SelectMany(static parent => parent.Objects.ForwardsOfT<Chain>())).Strict())
                   from links in chains.MapM(static chain => IO.lift(() => (Chain: chain, Count: chain.InnerDocument.Methods.RestorePlaceholders(ActionList.Empty))))
                   let changed = links.Filter(static row => row.Count > 0).Map<IDocumentObject>(static row => row.Chain).Strict()
                   from expired in IO.lift(() => (changed + GraphSearch.Reach(changed, static members => members.Choose(static member =>
                       Optional(member.Document?.Parent?.ParentObject)))).Iter(static member => member.Expire()))
                   from objects in IO.lift(() => document.Methods.RestorePlaceholders(actions))
                   from saved in when(!changed.IsEmpty && objects == 0 && actions is null, IO.lift(() => {
                       document.Modify();
                       _ = document.File.AutoSave(AutoSaveReason.ObjectAdded | AutoSaveReason.ObjectRemoved);
                       DocumentSolutions.Schedule(document);
                   })).As()
                   select objects + links.Sum(static row => row.Count)).OnMainThread.Uninterrupted)
               select (packages, restored);
    }

    internal static PluginRequirements Combined(IEnumerable<PluginRequirement> rows)
        => new([.. rows.GroupBy(static row => row.Id).Select(static group => {
            PluginRequirement first = group.First();
            bool core = group.Key == GrasshopperCorePlugin.CoreId || group.Any(static row => row.Core)
                || first.Installed is { } loaded && PluginRequirements.IsCorePlugin(loaded);
            return new PluginRequirement(group.Key, first.Name, first.Version, core, [.. group.SelectMany(static row => row.Objects).Distinct()]);
        })]);

    // --- [RESTORE]

    extension(PluginRequirement requirement) {
        public IO<PackageOffer> Offered => Session.Waited(token => Task.Run(() => PackageRestore.Offer(requirement), token));
    }

    extension(PluginRequirements required) {
        public IO<Seq<Fin<RestoreReport>>> Restore(bool fleeting = false, Option<IProgress<string>> log = default)
            => IO.lift(Fin<Seq<PluginRequirement>> () => {
                (Seq<PluginRequirement> damaged, Seq<PluginRequirement> packages) = toSeq(required.Missing).Partition(static requirement => requirement.Core);
                return damaged.IsEmpty
                    ? packages
                    : Error.Many(damaged.Map<Error>(static requirement => Fault.Of(RhinoReason.Unavailable, (requirement.Id, requirement.Name, requirement.Version))));
            }).Bind(packages => packages.MapM(requirement =>
                Restored(requirement, fleeting, log).Map<Fin<RestoreReport>>(static report => report)
                    | @catch(RhinoResults.NotCancelled, static error => IO.pure(Fin.Fail<RestoreReport>(error)))));
    }

    private static IO<RestoreReport> Restored(PluginRequirement requirement, bool fleeting, Option<IProgress<string>> log)
        => from offer in requirement.Offered
           from available in IO.lift(() => Fault.Unless(offer.IsAvailable, RhinoReason.Unavailable, (requirement.Id, offer.PackageName, offer.Obstacle)))
           from report in Session.Waited(token => Task.Run(() => PackageRestore.Restore(offer, fleeting, log.ValueUnsafe()), token))
           from restored in IO.lift(() => Fault.Unless(report.Success, RhinoReason.Unavailable, (requirement.Id, report.Outcome, report.Detail)))
           select report;
}
