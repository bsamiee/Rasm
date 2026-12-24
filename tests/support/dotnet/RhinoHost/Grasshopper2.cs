using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Rasm.Grasshopper;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperHost {
    private static readonly Lazy<Fin<Seq<Fin<Type>>>> s_registered =
        new(static () => Try.lift(static () => PluginShell.Registered(toSeq(Registered.Hosted).Filter(static item => item switch {
            Hosted.Object declared => declared.Host().IsSucc,
            Hosted.Plugin or Hosted.Data => true,
        }))).Run());

    public static IO<Document> Inert
        => Scopes.Acquired(
            IO.lift(Document.NewInertDocument).OnMainThread,
            static document => IO.lift(document.Close).OnMainThread);

    internal static IO<Unit> Loaded { get; } =
        InstalledPlugIns.Load(Grasshopper2.Folders.GrasshopperPluginId, new LoadOptions())
            .Bind(static _ => IO.lift(static () => {
                Fin<Unit> loaded = Try.lift(PluginServer.LoadAllScopedPlugins).Run().Map(static _ => unit);
                LoadState stage = PluginServer.LoadState;
                return Startup(loaded, PluginServer.State, stage, stage >= LoadState.Core ? s_registered.Value : Seq<Fin<Type>>());
            })).OnMainThread;

    internal static Fin<Unit> Startup(Fin<Unit> loaded, Plugins plugins, LoadState stage, Fin<Seq<Fin<Type>>> registered) {
        Seq<Error> failures = [
            .. loaded.FailSpan(),
            .. plugins.Failures.Select(static Error (failure) => Fault.Of(RhinoReason.Failed, (failure.location, failure.info.Kind),
                inner: failure.info.Exception is { } cause
                    ? Error.New(failure.info.Reason, Error.New(cause.Message, cause))
                    : Error.New(failure.info.Reason))),
            .. plugins.ScopedLocations.Select(static location => Fault.Of(RhinoReason.Unfinished, location)),
            .. stage < LoadState.Plugins && plugins is { FailedCount: 0, ScopedCount: 0 }
                ? Seq<Error>(Fault.Of(RhinoReason.Unfinished, (stage, LoadState.Plugins))) : [],
            .. registered.Match(Succ: static rows => rows.Partition().Fails, Fail: static error => Seq(error)),
        ];
        return failures.IsEmpty ? unit : Error.New(new InvalidOperationException(
            $"{nameof(Grasshopper2)} plug-in startup failed.", StartupException(Error.Many(failures))));
    }

    private static Exception StartupException(Error error)
        => error switch {
            ManyErrors multiple => new AggregateException(multiple.Errors.Map(StartupException)),
            { IsExpected: true } => error.Inner.Match(Some: inner => new InvalidOperationException(error.Message, StartupException(inner)), None: error.ToException),
            _ => error.ToException(),
        };
}
