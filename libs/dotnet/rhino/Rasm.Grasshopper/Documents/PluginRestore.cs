using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Installation { Permanent, Fleeting }

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readiness {
    public static HostEvent<LoadState> Changed { get; } = HostEvent
        .Of<EventHandler, EventArgs>(handler => PluginServer.LoadStateChanged += handler, handler => PluginServer.LoadStateChanged -= handler,
            static deliver => (_, args) => deliver(args))
        .Choose(static _ => Some(PluginServer.LoadState));

    public static IO<bool> Attainable(LoadState stage) => IO.lift(() => stage <= LoadState.Plugins || !RhinoApp.IsRunningHeadless);

    public static IO<Unit> Reached(LoadState stage)
        => from requested in IO.lift(() => Conversions.Known(stage))
           from reached in PluginServer.LoadState >= requested
               ? unitIO
               : Attainable(requested).Bind(attainable => attainable
                   ? Await(requested)
                   : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, (requested, PluginServer.LoadState))))
           select unit;

    private static IO<Unit> Await(LoadState requested)
        => (from signal in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from watched in Changed.Subscribe(state => ignore(state >= requested && signal.TrySetResult()))
            from started in IO.lift(() => requested <= LoadState.Plugins && PluginServer.LoadState < requested && !PluginServer.IsLoading)
                .Bind(start => when(start, Load(requested)).As()).OnMainThread
            from reached in IO.liftAsync(environment => PluginServer.LoadState >= requested
                ? Task.FromResult(unit)
                : signal.Task.WaitAsync(environment.Token).ToUnit())
            select unit).Bracket();

    private static IO<Unit> Load(LoadState requested)
        => from loaded in when(PluginServer.LoadState is LoadState.None,
               InstalledPlugIns.Load(Grasshopper2.Folders.GrasshopperPluginId, new LoadOptions()).Map(unit)).As()
           from result in IO.lift(PluginServer.LoadAllScopedPlugins)
           from ready in IO.lift(() => Fault.Unless(PluginServer.LoadState >= requested, RhinoReason.Unavailable, (requested, PluginServer.LoadState, result)))
           select unit;
}

public static class PluginRestore {
    public static IO<PluginRequirements> Required(GrasshopperSource source)
        => IO.lift(() => source.Stored).Bind(stored => stored.Match(
            Some: static file => IO.lift(() => PluginRequirements.FromFile(file.Path)),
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
           from restored in DocumentEdit.Exclusive(document, IO.lift(() => document.Methods.RestorePlaceholders()).OnMainThread)
           select (packages, restored);

    public static IO<Seq<Fin<RestoreReport>>> Restore(
        PluginRequirements requirements,
        Installation installation = Installation.Permanent,
        Option<IProgress<string>> log = default)
        => from mode in IO.lift(() => Conversions.Known(installation))
           from intact in IO.lift(() => Intact(requirements))
           from reports in toSeq(requirements.Restorable).MapM(requirement => Restored(requirement, mode is Installation.Fleeting, log).Try().runFin.As()).As()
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
