using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Installation { Permanent, Fleeting }

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readiness {
    public static HostEvent<LoadState> Changed { get; } = HostEvent
        .Of<EventHandler, EventArgs>(handler => PluginServer.LoadStateChanged += handler, handler => PluginServer.LoadStateChanged -= handler,
            static deliver => (_, args) => deliver(args))
        .Choose(static _ => Some(PluginServer.LoadState));

    public static IO<Unit> Reached(LoadState stage) => IO.lift(() => Conversions.Known(stage)).Bind(requested => PluginServer.LoadState >= requested ? unitIO : Await(requested));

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

    public static IO<(Seq<RestoreReport> Packages, int Objects)> Restore(
        Document document,
        Installation installation = Installation.Permanent,
        Option<IProgress<string>> log = default)
        => from required in Required(document)
           from packages in Restore(required, installation, log)
           from restored in DocumentEdit.Exclusive(document, IO.lift(() => document.Methods.RestorePlaceholders()).OnMainThread)
           select (packages, restored);

    public static IO<Seq<RestoreReport>> Restore(
        PluginRequirements requirements,
        Installation installation = Installation.Permanent,
        Option<IProgress<string>> log = default)
        => from mode in IO.lift(() => Conversions.Known(installation))
           from missing in IO.lift(() => toSeq(requirements.Missing).Traverse(static requirement =>
               Fault.Unless(!requirement.Core, RhinoReason.Unavailable, (requirement.Id, requirement.Name, requirement.Version)).Map(_ => requirement)).As())
           from reports in Calls.Each(missing.Map(requirement => Session.Waited(token => Task.Run(async () => {
               PackageOffer offer = await PackageRestore.Offer(requirement).WaitAsync(token).ConfigureAwait(false);
               return await PackageRestore.Restore(offer, mode is Installation.Fleeting, log.ValueUnsafe()).WaitAsync(token).ConfigureAwait(false);
           }, token))))
           select reports;
}
