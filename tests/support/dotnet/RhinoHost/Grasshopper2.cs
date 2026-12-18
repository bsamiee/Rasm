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
    private static readonly Lazy<Fin<Seq<Fin<Type>>>> s_registered =
        new(static () => Try.lift(static () => PluginShell.Registered(toSeq(Registered.Hosted))).Run());

    public static IO<Document> Inert
        => Scopes.Acquired(
            IO.lift(Document.NewInertDocument).OnMainThread,
            static document => IO.lift(document.Close).OnMainThread);

    internal static IO<Unit> Loaded { get; } =
        (InstalledPlugIns.Load(Grasshopper2.Folders.GrasshopperPluginId, new LoadOptions())
         >> IO.lift(static () => {
             Fin<Unit> loaded = Try.lift(PluginServer.LoadAllScopedPlugins).Run().Map(unit);
             LoadState stage = PluginServer.LoadState;
             return Startup(loaded, PluginServer.State, stage, stage >= LoadState.Core ? s_registered.Value : Fin.Succ(Seq<Fin<Type>>()));
         })).OnMainThread;

    internal static Fin<Unit> Startup(Fin<Unit> loaded, Plugins plugins, LoadState stage, Fin<Seq<Fin<Type>>> registered) {
        Seq<Error> failures = loaded.Match(Succ: static _ => Seq<Error>(), Fail: static error => Seq(error))
            + toSeq(plugins.Failures).Map(static Error (failure) => Fault.Of(RhinoReason.Failed, (failure.location, failure.info.Kind),
                inner: failure.info.Exception is { } cause
                    ? Error.New(failure.info.Reason, Error.New(cause.Message, cause))
                    : Error.New(failure.info.Reason)))
            + toSeq(plugins.ScopedLocations).Map(static Error (location) => Fault.Of(RhinoReason.Unfinished, location))
            + (stage < LoadState.Plugins && plugins is { FailedCount: 0, ScopedCount: 0 }
                ? Seq<Error>(Fault.Of(RhinoReason.Unfinished, (stage, LoadState.Plugins))) : [])
            + registered.Match(
                Succ: static rows => toSeq(rows.OfType<Fin<Type>.Fail>().Select(static row => row.Error)),
                Fail: static error => Seq(error));
        return failures.IsEmpty ? unit : Error.New(new InvalidOperationException(
            $"{nameof(Grasshopper2)} plug-in startup failed.", StartupException(Error.Many(failures))));
    }

    private static Exception StartupException(Error error)
        => error switch {
            ManyErrors multiple => new AggregateException(multiple.Errors.Map(StartupException)),
            { IsExpected: true, Inner: { IsSome: true } inner } => new InvalidOperationException(error.Message, StartupException(inner.ValueUnsafe())),
            _ => error.ToException(),
        };

    public static Fin<Tree<T>> Output<T>(IParameter output, CancellationToken token) where T : notnull
        => token.IsCancellationRequested ? Errors.Cancelled
            : output.State.Data.Tree() switch {
                Tree<T> typed => typed,
                null => Fault.Of(RhinoReason.Missing, output.InstanceId),
                var tree => Try.lift(() => tree.MapPears<T>((site, pear) => pear switch {
                    Pear<T> native => Fin.Succ(native),
                    { Item: T item } => Fin.Succ(Garden.Pear(item, pear.Meta)),
                    _ => Fault.Of(RhinoReason.Mismatched, (output.InstanceId, site, pear.Type, typeof(T))),
                }, token)).Run(),
            };
}
