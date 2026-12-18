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

    public sealed record Joined : Recording;

    public sealed record Empty : Recording;

    public sealed record Unrecorded : Recording;
}

public sealed record Committed<T>(T Value, Recording Recording);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Commits {

    // --- [RECORDS]

    public static IO<Committed<T>> Commit<T>(RhinoDoc doc, string name, IO<T> edit, Option<Redraw> redraw = default, bool echo = false)
        => IO.lift(() => (doc.UndoRecordingEnabled, doc.UndoRecordingIsActive)).Bind(state => state switch {
            (false, _) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), edit).Map(static value => new Committed<T>(value, new Recording.Unrecorded())),
            (true, true) => redraw.Fold(edit, (body, policy) => Drawn(doc, policy, body)).Map(static value => new Committed<T>(value, new Recording.Joined())),
            (true, false) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), Recorded(doc, name, edit)),
        }).Bind(committed => when(echo && committed.Recording is Recording.Own, IO.lift(() => RhinoApp.WriteLine(name))).As().Map(_ => committed)).OnMainThread;

    private static IO<Committed<T>> Recorded<T>(RhinoDoc doc, string name, IO<T> edit)
        => IO.env.Bind(scope => (
            from serial in IO.lift(() => Conversions.Present(doc.BeginUndoRecord(name)).ToFin(Fault.Of(RhinoReason.Unavailable, name)))
            from outcome in IO.liftVAsync(() => edit.RunAsync(scope)).Try().Run().As()
            from ended in IO.lift(() => Fault.Unless(doc.EndUndoRecord(serial), RhinoReason.Declined, serial)).OnMainThread
                .MapFail(failure => outcome.Match(_ => failure, original => Error.Many(Seq(original, failure))))
            from position in IO.lift(() => System.Array.FindIndex(doc.GetUndoRecords(), record => record.SerialNumber == serial)).OnMainThread
            from committed in outcome.Match(
                Succ: value => IO.pure(new Committed<T>(value, position >= 0 ? new Recording.Own(serial) : new Recording.Empty())),
                Fail: error => Rollback(doc, serial, position)
                    .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Committed<T>>(error))
            select committed).Uninterrupted);

    private static IO<Unit> Rollback(RhinoDoc doc, uint serial, int position)
        => position switch {
            < 0 => unitIO,
            0 => (from owned in IO.lift(() => Fault.Unless(doc.GetUndoRecords() is [var first, ..] && first.SerialNumber == serial, RhinoReason.Mismatched, serial))
                  from undone in UndoRecords.Undo(doc)
                  from redone in IO.lift(() => doc.GetRedoRecords() switch {
                      [var only] when only.SerialNumber == serial => IO.lift(doc.ClearRedoRecords),
                      [] => unitIO,
                      _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, serial)),
                  }).Flatten()
                  select unit).OnMainThread,
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, serial, position)),
        };

    // --- [REDRAW]

    public static IO<T> Drawn<T>(RhinoDoc doc, Redraw redraw, IO<T> body)
        => redraw switch {
            Redraw.Silent => body,
            Redraw.View view => body.Ensuring(IO.lift(view.Target.Redraw).OnMainThread),
            Redraw.AllViews all => body.Ensuring(IO.lift(() => doc.Views.Redraw(all.Deferred)).OnMainThread),
            Redraw.Overlays overlays => body.Ensuring(IO.lift(() => overlays.Target
                .Match(Some: static view => Seq(view), None: () => toSeq(doc.Views.GetViewList(ViewTypeFilter.All)))
                .Iter(static view => view.RedrawOverlays())).OnMainThread),
            Redraw.Suppressed suppressed => IO.lift(() => doc.Views.RedrawEnabled).OnMainThread.Bind(prior =>
                (IO.lift(() => doc.Views.EnableRedraw(enable: false, redrawDocument: false, redrawLayers: false)).OnMainThread >> body)
                    .Ensuring(Calls.Each(Seq(
                        IO.lift(() => doc.Views.EnableRedraw(prior, redrawDocument: false, suppressed.RepaintLayers)),
                        when(prior, IO.lift(() => doc.Views.Redraw(suppressed.Deferred))).As())).OnMainThread)),
        };
}
