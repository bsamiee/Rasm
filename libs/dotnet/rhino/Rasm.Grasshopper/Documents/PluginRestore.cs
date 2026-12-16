using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Readiness {

    // --- [STAGES]

    public static HostEvent<LoadState> Changed { get; } = HostEvent
        .Of<EventHandler, EventArgs>(
            static handler => PluginServer.LoadStateChanged += handler,
            static handler => PluginServer.LoadStateChanged -= handler,
            static deliver => (_, args) => deliver(args))
        .Choose(static _ => Some(PluginServer.LoadState));

    public static IO<Unit> Reached(LoadState stage)
        => (from signal in IO.lift(static () => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            from watched in Changed.Subscribe(state => ignore(state >= stage && signal.TrySetResult()))
            from started in iff(
                IO.lift(() => stage <= LoadState.Plugins && PluginServer.LoadState is LoadState.None),
                InstalledPlugIns.Load(Grasshopper2.Folders.GrasshopperPluginId, new LoadOptions()).Bind(static _ => IO.lift(static () => ignore(PluginServer.LoadAllScopedPlugins()))).OnMainThread,
                unitIO).As()
            from current in IO.lift(() => ignore(PluginServer.LoadState >= stage && signal.TrySetResult()))
            from reached in IO.liftAsync(environment => signal.Task.WaitAsync(environment.Token).ToUnit())
            select unit).Bracket();
}

public static class PluginRestore {

    // --- [REQUIREMENTS]

    public static IO<PluginRequirements> Required(GrasshopperSource source)
        => IO.lift(() => source.Stored).Bind(stored => stored.Match(
            Some: static path => IO.lift(() => PluginRequirements.FromFile(path)),
            None: () => source.Open(new Opening()).Bind(static document => Required(document)).Bracket()));

    public static IO<PluginRequirements> Required(Document document, bool selectedOnly = false) => IO.lift(() => PluginRequirements.FromDocument(document, selectedOnly));

    // --- [RESTORE]

    public static IO<Seq<RestoreReport>> Restore(PluginRequirements requirements, bool fleeting = false, Option<IProgress<string>> log = default)
        => toSeq(requirements.Restorable).MapM(requirement => Session.Waited(token => PackageRestore.Offer(requirement).WaitAsync(token))
            .Bind(offer => Session.Waited(token => PackageRestore.Restore(offer, fleeting, log.ValueUnsafe()).WaitAsync(token))));
}
