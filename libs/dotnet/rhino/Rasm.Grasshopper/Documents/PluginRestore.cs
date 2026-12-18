using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Undo;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Documents;

public enum Installation { Permanent, Fleeting }

public static class Readiness {
    public static HostEvent<LoadState> Changed { get; } = HostEvent
        .Of<EventHandler, EventArgs>(static handler => PluginServer.LoadStateChanged += handler, static handler => PluginServer.LoadStateChanged -= handler,
            static deliver => (_, args) => deliver(args))
        .Choose(static _ => Some(PluginServer.LoadState));

    public static IO<bool> Attainable(LoadState stage)
        => IO.lift(() => Conversions.Known(stage).Map(static known => known <= LoadState.Plugins || !RhinoApp.IsRunningHeadless));

    public static IO<Unit> Reached(LoadState stage)
        => from requested in IO.lift(() => Conversions.Known(stage))
           from current in IO.lift(static () => PluginServer.LoadState)
           from reached in current >= requested
               ? unitIO
               : Attainable(requested).Bind(attainable => attainable
                   ? Await(requested)
                   : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, (requested, current))))
           select unit;

    private static IO<Unit> Await(LoadState requested)
        => (from signal in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from watched in Changed.Subscribe(state => ignore(state >= requested && signal.TrySetResult()))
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
}

public static class PluginRestore {
    public static bool Available => PackageRestore.Available;

    public static IO<Seq<FleetingPlugin>> Fleeting => IO.lift(static () => toSeq(FleetingPlugins.All).Strict());

    public static IO<bool> IsFleeting(Guid plugin) => IO.lift(() => FleetingPlugins.IsFleeting(plugin));

    public static HostEvent<Seq<FleetingPlugin>> FleetingChanged { get; } = HostEvent
        .Of<EventHandler, EventArgs>(static handler => FleetingPlugins.Changed += handler, static handler => FleetingPlugins.Changed -= handler,
            static deliver => (_, args) => deliver(args))
        .Choose(static _ => Some(toSeq(FleetingPlugins.All).Strict()));

    public static IO<PluginRequirements> Required(GrasshopperSource source)
        => source.Stored().Bind(stored => stored.Match(
            Some: static file => IO.lift(() => Fault.Unless(File.Exists(file.Path), RhinoReason.Missing, file.Path)
                .Map(_ => PluginRequirements.FromFile(file.Path))),
            None: () => source.Open(new Opening()).Bind(static document => Required(document)).Bracket()));

    public static IO<PluginRequirements> Required(Document document, FileContents contents = FileContents.All)
        => IO.lift(() => PluginRequirements.FromDocument(document, contents.HasFlag(FileContents.SelectedObjects))).OnMainThread;

    public static IO<PackageOffer> Offered(PluginRequirement requirement)
        => Session.Waited(token => Task.Run(() => PackageRestore.Offer(requirement).WaitAsync(token), token));

    public static IO<(Seq<Fin<RestoreReport>> Packages, int Objects)> Restore(
        Document document,
        Installation installation = Installation.Permanent,
        Option<IProgress<string>> log = default)
        => from required in Required(document)
           from packages in Restore(required, installation, log)
           from count in IO.lift(static () => Ref(0))
           from applied in DocumentEdit.Apply(document, new VerbNoun("Restore", "Missing Objects"),
               new DocumentEdit.Effect(actions => IO.lift(() => document.Methods.RestorePlaceholders(actions))
                   .Bind(replaced => count.SwapIO(_ => replaced)).Map(unit)))
           from restored in atomicIO(() => count.Value)
           from scheduled in when(restored > 0 && applied.Node.IsNone, IO.lift(() => Solutions.Schedule(document)).OnMainThread).As()
           select (packages, restored);

    public static IO<Seq<Fin<RestoreReport>>> Restore(
        PluginRequirements requirements,
        Installation installation = Installation.Permanent,
        Option<IProgress<string>> log = default)
        => from mode in IO.lift(() => Conversions.Known(installation))
           from intact in IO.lift(() => Intact(requirements))
           from reports in toSeq(requirements.Restorable).MapM(requirement =>
               Restored(requirement, mode is Installation.Fleeting, log).Map<Fin<RestoreReport>>(static report => report)
                   | @catch(static error => !error.IsCancellation && !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<RestoreReport>(error))))
           select reports;

    public static Fin<Seq<RestoreReport>> Settled(Seq<Fin<RestoreReport>> reports)
        => reports.Choose(static report => report.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))) switch {
            { IsEmpty: true } => reports.Choose(static report => report.ToOption()),
            var failures => Error.Many(failures),
        };

    public static IO<Unit> Keep(Guid plugin)
        => IO.lift(() => Fault.Unless(FleetingPlugins.Promote(plugin), RhinoReason.Missing, plugin)).OnMainThread;

    private static Fin<Unit> Intact(PluginRequirements requirements)
        => toSeq(requirements.Missing).Filter(static requirement => requirement.Core) switch {
            { IsEmpty: true } => unit,
            var damaged => Error.Many(damaged.Map<Error>(static requirement => Fault.Of(RhinoReason.Unavailable, (requirement.Id, requirement.Name, requirement.Version)))),
        };

    private static IO<RestoreReport> Restored(PluginRequirement requirement, bool fleeting, Option<IProgress<string>> log)
        => from offer in Offered(requirement)
           from available in IO.lift(() => Fault.Unless(offer.IsAvailable, RhinoReason.Unavailable, (requirement.Id, offer.PackageName, offer.Obstacle)))
           from report in Session.Waited(token => Task.Run(() => PackageRestore.Restore(offer, fleeting, log.ValueUnsafe()).WaitAsync(token), token))
           from restored in IO.lift(() => Fault.Unless(report.Success, RhinoReason.Unavailable, (requirement.Id, report.Outcome, report.Detail)).Map(_ => report))
           select restored;
}
