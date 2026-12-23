using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HoldMode {
    public sealed record Transient(bool PreserveModified = true) : HoldMode;

    public sealed record Committed(string Label) : HoldMode;
}

public sealed record HoldScope(Option<Seq<Guid>> Viewports = default, Option<HoldMode> Mode = default) {
    public HoldMode EffectiveMode => Mode.IfNone(static () => new HoldMode.Transient());
}

public sealed record DocumentHold(IO<Unit> Revert, IO<Unit> Release) {
    public static DocumentHold Empty { get; } = new(unitIO, unitIO);

    public DocumentHold Combine(DocumentHold next)
        => new(Calls.Each(Seq(next.Revert, Revert)).Map(unit), Calls.Each(Seq(next.Release, Release)).Map(unit).Uninterrupted);

    public static IO<T> Run<T>(RhinoDoc doc, HoldScope scope, IO<DocumentHold> acquire, IO<T> body)
        => scope.EffectiveMode switch {
            HoldMode.Transient transient => Histories.PauseRecording(doc, Histories.PauseReplay(Scoped(doc, acquire, body, (live, wasModified, _, hold) =>
                    Calls.Each(Seq(
                        hold.Revert,
                        when(transient.PreserveModified && !wasModified, IO.lift(() => { live.Modified = false; }).OnMainThread).As())).Map(unit)))),
            HoldMode.Committed committed => Commits.Commit(doc, committed.Label,
                Scoped(doc, acquire, body, static (_, _, outcome, hold) => outcome.IsFail ? hold.Revert : unitIO)).Map(static result => result.Value),
        };

    internal static IO<T> Scoped<T>(
        RhinoDoc doc, IO<DocumentHold> acquire, IO<T> body, Func<RhinoDoc, bool, Fin<T>, DocumentHold, IO<Unit>> finish) {
        return IO.env.Bind(Held);

        IO<T> Held(EnvIO scope)
            => (from state in IO.lift(() => (Serial: doc.RuntimeSerialNumber, doc.Modified)).OnMainThread
                from hold in acquire.Scoped(Some(scope))
                from outcome in IO.liftVAsync(() => body.RunAsync(scope)).Try().Run().As()
                from cleaned in Cleaned(state.Serial, state.Modified, outcome, hold)
                from result in IO.lift(outcome)
                select result).Uninterrupted;

        IO<Unit> Cleaned(uint serial, bool modified, Fin<T> outcome, DocumentHold hold) {
            IO<Unit> restore = IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread
                .Bind(live => live.Map(open => finish(open, modified, outcome, hold)).IfNone(unitIO));
            return Calls.Each(Seq(restore, hold.Release)).Map(unit).Uninterrupted
                .MapFail(failure => outcome.Match(_ => failure, original => Error.Many(Seq(original, failure))));
        }
    }
}
