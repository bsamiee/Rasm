using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Redraw {
    public sealed record AllViews(bool Deferred = false) : Redraw;

    public sealed record View(RhinoView Target) : Redraw;

    public sealed record Suppressed(bool Deferred, bool RepaintLayers) : Redraw;

    public sealed record Silent : Redraw;

    public sealed record Overlays(Option<RhinoView> Target = default) : Redraw;
}

public sealed record Committed<T>(T Value, Option<uint> Record);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Commits {

    // --- [RECORDS]

    public static IO<Committed<T>> Commit<T>(RhinoDoc doc, string name, IO<T> edit, Option<Redraw> redraw = default)
        => IO.lift(() => (doc.UndoRecordingEnabled, doc.UndoRecordingIsActive)).Bind(state => state switch {
            (false, _) => IO.fail<Committed<T>>(Fault.Of(RhinoReason.Unavailable, nameof(RhinoDoc.UndoRecordingEnabled))),
            (true, true) => redraw.Match(Some: drawn => Drawn(doc, drawn, edit), None: () => edit).Map(static value => new Committed<T>(value, None)),
            (true, false) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), IO.liftVAsync(environment =>
                (from begun in IO.lift(() => Conversions.Present(doc.BeginUndoRecord(name)))
                 from value in edit.Scoped(Some(environment)).Catch(IO<T> (Error error) => Ended(doc, begun).Bind(IO<Unit> (Option<uint> kept) => when(kept.IsSome, UndoRecords.Undo(doc) >> IO.lift(doc.ClearRedoRecords)).As()).MapFail(Error (Error failed) => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))
                 from record in Ended(doc, begun)
                 select new Committed<T>(value, record)).RunAsync(CancellationToken.None))),
        });

    private static IO<Option<uint>> Ended(RhinoDoc doc, Option<uint> begun)
        => begun.Traverse(serial => Products.Accepted(() => doc.EndUndoRecord(serial))).As()
            .Bind(_ => IO.lift(() => begun.Filter(serial => toSeq(doc.GetUndoRecords()).Head.Map(static entry => entry.SerialNumber) == Some(serial))));

    // --- [REDRAW]

    public static IO<T> Drawn<T>(RhinoDoc doc, Redraw redraw, IO<T> body)
        => IO.liftVAsync(environment => Redrawn(doc, redraw, body.Scoped(Some(environment))).RunAsync(CancellationToken.None));

    private static IO<T> Redrawn<T>(RhinoDoc doc, Redraw redraw, IO<T> scoped)
        => redraw switch {
            Redraw.Silent => scoped,
            Redraw.View view => scoped.Ensuring(IO.lift(view.Target.Redraw)),
            Redraw.AllViews all => scoped.Ensuring(IO.lift(() => doc.Views.Redraw(all.Deferred))),
            Redraw.Overlays overlays => scoped.Ensuring(IO.lift(() =>
                overlays.Target.Match(Some: static view => Seq(view), None: () => toSeq(doc.Views.GetViewList(ViewTypeFilter.All))).Iter(static view => view.RedrawOverlays()))),
            Redraw.Suppressed suppressed => IO.lift(() => doc.Views.RedrawEnabled).Bind(prior =>
                (IO.lift(() => doc.Views.EnableRedraw(enable: false, redrawDocument: false, redrawLayers: false)) >> scoped).Ensuring(Products.Each(Seq(
                    IO.lift(() => doc.Views.EnableRedraw(prior, redrawDocument: false, suppressed.RepaintLayers)),
                    when(prior, IO.lift(() => doc.Views.Redraw(suppressed.Deferred))).As())))),
        };
}
