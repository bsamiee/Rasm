using System.ComponentModel;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One value for each open document, made on first use. Callers who ask while it is being made wait for it, and one that failed is made again")]
public sealed record DocumentSlot<T>(Guid Key) where T : notnull {
    private Ref<Option<AsyncLazy<T>>> Cell(RhinoDoc doc) => doc.RuntimeData.GetValue(this, static _ => Ref(Option<AsyncLazy<T>>.None));

    public IO<Option<T>> Read(RhinoDoc doc)
        => IO.lift(() => Cell(doc).Value.Filter(static held => held.IsValueFactoryCompleted).Map(static held => held.GetValue())).OnMainThread;

    public IO<bool> Remove(RhinoDoc doc) => IO.lift(() => Cell(doc)).Bind(static cell => cell.Exchange(static _ => None)).Map(static prior => prior.IsSome).OnMainThread;

    public IO<T> GetOrAdd(RhinoDoc doc, IO<T> create)
        => (from environment in IO.env
            from cell in IO.lift(() => Cell(doc))
            let made = Made(cell, create, environment)
            from prior in cell.Exchange(held => held || Some(made))
            from value in prior.Match(
                Some: static held => held.IsValueFactoryCompleted ? IO.lift(() => held.GetValue()) : Session.Waited(held.GetValueAsync),
                None: () => IO.liftAsync(scope => made.GetValueAsync(scope.Token)))
            select value).OnMainThread;

    private static AsyncLazy<T> Made(Ref<Option<AsyncLazy<T>>> cell, IO<T> create, EnvIO environment) {
        AsyncLazy<T>? made = null;
        made = new AsyncLazy<T>(() => create.Ensuring(outcome => when(outcome.IsFail,
            cell.Exchange(held => held.Filter(kept => !ReferenceEquals(kept, made))).Map(static _ => unit)).As()).RunAsync(environment).AsTask(), joinableTaskFactory: null);
        return made;
    }
}
