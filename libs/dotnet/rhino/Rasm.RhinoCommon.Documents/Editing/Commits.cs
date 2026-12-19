using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Redraw {
    public sealed record AllViews(bool Deferred = false) : Redraw;

    public sealed record View(RhinoView Target) : Redraw;

    public sealed record Suppressed(bool Deferred, bool RepaintLayers) : Redraw;

    public sealed record Silent : Redraw;

    public sealed record Overlays(Option<RhinoView> Target = default) : Redraw;
}

public closed record Recording {
    public sealed record Own(uint SerialNumber) : Recording;

    public sealed record Joined(Option<Func<RhinoDoc, IO<DocumentHold>>> Savepoint = default) : Recording;

    public sealed record Empty : Recording;

    public sealed record Unrecorded : Recording;
}

public sealed record Committed<T>(T Value, Recording Recording);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Commits {

    // --- [RECORDS]

    public static IO<Committed<T>> Commit<T>(
        RhinoDoc doc, string name, IO<T> edit, Option<Redraw> redraw = default, bool echo = false, Option<Func<RhinoDoc, IO<DocumentHold>>> savepoint = default)
        => IO.lift(() => (doc.UndoRecordingEnabled, doc.UndoRecordingIsActive)).Bind(state => state switch {
            (false, _) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), edit).Map(static value => new Committed<T>(value, new Recording.Unrecorded())),
            (true, true) => redraw.Fold(
                    savepoint.Match(
                        Some: acquire => DocumentHold.Scoped(doc, acquire(doc), edit, static (_, _, outcome, hold) => outcome.IsFail ? hold.Revert : unitIO),
                        None: () => edit),
                    (body, policy) => Drawn(doc, policy, body))
                .Map(value => new Committed<T>(value, new Recording.Joined(savepoint))),
            (true, false) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), Recorded(doc, name, edit)),
        }).Bind(committed => when(echo && committed.Recording is not Recording.Empty, IO.lift(() => RhinoApp.WriteLine(name))).As().Map(_ => committed)).OnMainThread;

    private static IO<Committed<T>> Recorded<T>(RhinoDoc doc, string name, IO<T> edit)
        => IO.env.Bind(scope => (
            from docSerial in IO.lift(() => doc.RuntimeSerialNumber)
            from serial in IO.lift(() => Conversions.Present(doc.BeginUndoRecord(name)).ToFin(Fault.Of(RhinoReason.Unavailable, name)))
            from outcome in IO.liftVAsync(() => edit.RunAsync(scope)).Try().Run().As()
            from live in Live(docSerial)
            from committed in live.Match(
                Some: open =>
                    from ended in (open.CurrentUndoRecordSerialNumber == serial
                            ? IO.lift(() => Fault.Unless(open.EndUndoRecord(serial), RhinoReason.Declined, serial)).OnMainThread
                            : unitIO)
                        .MapFail(failure => outcome.Match(_ => failure, original => Error.Many(Seq(original, failure))))
                    from position in IO.lift(() => System.Array.FindIndex(open.GetUndoRecords(), record => record.SerialNumber == serial)).OnMainThread
                    from finished in outcome.Match(
                        Succ: value => IO.pure(new Committed<T>(value, position >= 0 ? new Recording.Own(serial) : new Recording.Empty())),
                        Fail: error => Rollback(docSerial, serial, position)
                            .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Committed<T>>(error))
                    select finished,
                None: () => outcome.Match(
                    Succ: static value => IO.pure(new Committed<T>(value, new Recording.Empty())),
                    Fail: IO.fail<Committed<T>>))
            select committed).Uninterrupted);

    private static IO<Unit> Rollback(uint docSerial, uint serial, int position)
        => position switch {
            < 0 => unitIO,
            _ => Live(docSerial).Bind(live => live.Match(
                Some: open => (
                    from expected in IO.lift(() => open.GetUndoRecords() is var records && records.Length > position && records[position].SerialNumber == serial
                        ? Fin.Succ(toSeq(records.Take(position + 1)).Map(static record => record.SerialNumber).Strict())
                        : Fault.Of(RhinoReason.Mismatched, serial, position))
                    from step in UndoRecords.UndoTo(open, serial)
                    from matched in IO.lift(Fault.Unless(step.Completed == expected.Count, RhinoReason.Mismatched, (serial, step.Completed, expected.Count)))
                    from stillLive in Live(docSerial)
                    from cleared in stillLive.Match(
                        Some: active => IO.lift(() => toSeq(active.GetRedoRecords()).Map(static record => record.SerialNumber).Strict() switch {
                            { IsEmpty: true } => unitIO,
                            var redos when redos == expected.Rev() => IO.lift(active.ClearRedoRecords),
                            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, serial, position)),
                        }).Flatten(),
                        None: static () => unitIO)
                    select unit).OnMainThread,
                None: static () => unitIO)),
        };

    // --- [REDRAW]

    public static IO<T> Drawn<T>(RhinoDoc doc, Redraw redraw, IO<T> body)
        => redraw switch {
            Redraw.Silent => body,
            Redraw.View view => IO.lift(() => doc.RuntimeSerialNumber).OnMainThread.Bind(serial =>
                body.Ensuring(Live(serial).Bind(live => live.Match(Some: _ => IO.lift(view.Target.Redraw), None: static () => unitIO)).OnMainThread)),
            Redraw.AllViews all => IO.lift(() => doc.RuntimeSerialNumber).OnMainThread.Bind(serial =>
                body.Ensuring(Live(serial).Bind(live => live.Match(Some: open => IO.lift(() => open.Views.Redraw(all.Deferred)), None: static () => unitIO)).OnMainThread)),
            Redraw.Overlays overlays => IO.lift(() => doc.RuntimeSerialNumber).OnMainThread.Bind(serial =>
                body.Ensuring(Live(serial).Bind(live => live.Match(
                    Some: open => IO.lift(() => overlays.Target
                        .Match(Some: static view => Seq(view), None: () => toSeq(open.Views.GetViewList(ViewTypeFilter.All)))
                        .Iter(static view => view.RedrawOverlays())),
                    None: static () => unitIO)).OnMainThread)),
            Redraw.Suppressed suppressed => IO.env.Bind(scope => (
                from state in IO.lift(() => (Serial: doc.RuntimeSerialNumber, Prior: doc.Views.RedrawEnabled)).OnMainThread
                from disabled in IO.lift(() => doc.Views.EnableRedraw(enable: false, redrawDocument: false, redrawLayers: false)).OnMainThread
                from outcome in IO.liftVAsync(() => body.RunAsync(scope)).Try().Run().As()
                from restored in Live(state.Serial).Bind(live => live.Match(
                        Some: open => Calls.Each(Seq(
                            IO.lift(() => open.Views.EnableRedraw(state.Prior, redrawDocument: false, suppressed.RepaintLayers)),
                            when(state.Prior && outcome.IsSucc, IO.lift(() => open.Views.Redraw(suppressed.Deferred))).As())).Map(unit),
                        None: static () => unitIO)).OnMainThread
                    .MapFail(failure => outcome.Match(_ => failure, original => Error.Many(Seq(original, failure))))
                from result in IO.lift(outcome)
                select result).Uninterrupted),
        };

    private static IO<Option<RhinoDoc>> Live(uint serial) => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread;
}
