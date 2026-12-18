using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Rasm.Grasshopper;
using Rasm.Grasshopper.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.RhinoCommon.Host;

public static class GrasshopperHost {
    public static IO<Document> Inert
        => Scopes.Acquired(
            IO.lift(static () => Document.NewInertDocument()).OnMainThread,
            static document => IO.lift(document.Close).OnMainThread);

    internal static IO<Unit> Loaded { get; } =
        (from loaded in InstalledPlugIns.Load(new PlugInReference.Named(nameof(Grasshopper2)), new LoadOptions())
         from plugins in IO.lift(PluginServer.LoadAllScopedPlugins)
         from available in IO.lift(static Fin<Unit> () => PluginServer.State switch {
             { FailedCount: > 0, Failures: var failures } => Error.Many(toSeq(failures).Map(static Error (failure) => Fault.Of(
                 RhinoReason.Failed, (failure.location, failure.info.Kind), inner: failure.info.Exception is { } cause
                     ? Error.New(failure.info.Reason, cause)
                     : Error.New(failure.info.Reason)))),
             { ScopedCount: > 0, ScopedLocations: var locations } => Fault.Of(RhinoReason.Unfinished, toSeq(locations).Strict()),
             _ => unit,
         })
         from registered in IO.lift(static () => PluginShell.Registered(toSeq(Registered.Hosted)))
         select unit).OnMainThread;

    public static Fin<Tree<T>> Output<T>(IParameter output, CancellationToken token) where T : notnull
        => token.IsCancellationRequested ? Errors.Cancelled
            : output.State.Data.Tree() switch {
                Tree<T> typed => typed,
                null => Fault.Of(RhinoReason.Missing, output.InstanceId),
                var tree => Try.lift(() => tree.MapPears<T>((site, pear) => pear.Item is T item
                    ? Fin.Succ(Garden.Pear(item, pear.Meta))
                    : Fault.Of(RhinoReason.Mismatched, (output.InstanceId, site, pear.Type, typeof(T))), token))
                    .Run().MapFail(error => token.IsCancellationRequested ? Errors.Cancelled : error),
            };
}
