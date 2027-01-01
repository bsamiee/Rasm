using Rasm.RhinoCommon.Documents.Events;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HoldMode {
    public sealed record Transient(bool PreserveModified = true) : HoldMode;
    public sealed record Committed(string Label) : HoldMode;
}

public sealed record HoldScope(Option<Seq<Guid>> Viewports = default) {
    public HoldMode Mode { get; init; } = new HoldMode.Transient();
}

public sealed record DocumentHold(IO<Unit> Revert) : Monoid<DocumentHold> {
    public static DocumentHold Empty { get; } = new(unitIO);

    public DocumentHold(IO<Unit> revert, IO<Unit> release) : this(revert) => Disposal = release;

    internal IO<Unit> Disposal { get; } = unitIO;
    internal Seq<IO<Unit>> Commit { get; init; }
    public IO<Unit> Release => Commit.IsEmpty ? Disposal : Commit.IterM(identity).Ensuring(outcome => outcome.IsFail ? Revert : unitIO).Ensuring(Disposal);
    internal IO<Unit> Reverted => Revert.Ensuring(Disposal);

    internal static DocumentHold Temporary(IO<bool> present, IO<Unit> restore, IO<Unit> delete)
        => new(when(present, restore.Ensuring(delete)).As()) { Commit = [when(present, delete).As()] };

    public DocumentHold Combine(DocumentHold next)
        => new(Seq(next.Revert, Revert).RunEvery(), Seq(next.Disposal, Disposal).RunEvery().Uninterrupted) { Commit = next.Commit + Commit };

    public IO<T> OrRevert<T>(IO<T> body) => body.Ensuring(outcome => outcome.IsFail ? Reverted : unitIO);

    public static IO<DocumentHold> Sequence<T>(Seq<T> rows, Func<T, IO<DocumentHold>> acquire)
        => IO.env.Bind(scope => rows.FoldM(Empty, (held, row) => held.OrRevert(IO.lift(() => acquire(row)).Flatten().Scoped(Some(scope))).Map(held.Combine)).Uninterrupted);

    public static IO<T> Run<T>(RhinoDoc doc, HoldScope scope, IO<DocumentHold> acquire, IO<T> body)
        => scope.Mode switch {
            HoldMode.Committed committed => Commits.Commit(doc, committed.Label, EditTransaction.Held(acquire, body)),
            HoldMode.Transient transient => Histories.PauseRecording(doc, Histories.PauseReplay(IO.env.Bind(caller => (
                from prior in IO.lift(() => (doc.RuntimeSerialNumber, doc.Modified)).OnMainThread
                let live = IO.lift(() => RhinoDoc.Live(prior.RuntimeSerialNumber)).OnMainThread
                from result in acquire.Scoped(Some(caller)).Using(_ => body.Scoped(Some(caller)), hold =>
                        live.Bind(open => open.IsSome ? hold.Revert : unitIO).Ensuring(hold.Disposal))
                    .Ensuring(when(transient.PreserveModified, live.Bind(open => open.Map(current => DocumentSource.SetModified(current, prior.Modified))
                        .IfNone(unitIO)).OnMainThread).As())
                select result).Uninterrupted))),
        };
}
