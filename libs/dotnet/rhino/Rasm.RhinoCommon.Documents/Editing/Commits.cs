using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public static IO<T> Commit<T>(RhinoDoc doc, string name, IO<T> edit, Option<Redraw> redraw = default, bool echo = false)
        => Record(doc, name, edit, redraw, echo).Map(static committed => committed.Value);

    public static IO<T> Write<T>(RhinoDoc doc, IO<T> edit, Option<Redraw> redraw = default, [CallerMemberName] string operation = "")
        => IO.lift(() => Session.PlugIn.Map(static plugIn => plugIn.Name).IfFail(_ => operation))
            .Bind(name => Commit(doc, name, edit, redraw || Some<Redraw>(new Redraw.Silent())));

    public static IO<Committed<T>> Record<T>(RhinoDoc doc, string name, IO<T> edit, Option<Redraw> redraw = default, bool echo = false)
        => IO.lift(() => (doc.UndoRecordingEnabled && !UndoRecords.Replays(doc), doc.UndoRecordingIsActive)).Bind(state => state switch {
            (false, _) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), EditTransaction.Joined(doc, edit))
                .Map(static value => new Committed<T>(value, new Recording.Unrecorded())),
            (true, true) => redraw.Fold(EditTransaction.Joined(doc, edit), (body, policy) => Drawn(doc, policy, body))
                .Map(static value => new Committed<T>(value, new Recording.Joined())),
            (true, false) => Drawn(doc, redraw.IfNone(static () => new Redraw.AllViews()), Recorded(doc, name, edit)),
        }).Bind(committed => when(echo && committed.Recording is Recording.Own, IO.lift(() => RhinoApp.WriteLine(name))).As().Map(_ => committed)).OnMainThread;

    private static IO<Committed<T>> Recorded<T>(RhinoDoc doc, string name, IO<T> edit) {
        return IO.env.Bind(Run);

        IO<Committed<T>> Run(EnvIO scope)
            => (from docSerial in IO.lift(() => doc.RuntimeSerialNumber)
                from serial in IO.lift(() => Conversions.Present(doc.BeginUndoRecord(name)).ToFin(Fault.Of(RhinoReason.Unavailable, name)))
                from attempt in EditTransaction.Owned(doc, IO.liftVAsync(() => edit.RunAsync(scope)))
                from committed in IO.lift(() => Finish(docSerial, serial, attempt.Outcome, attempt.Shared)).OnMainThread
                    | @catch(error => attempt.Settled.OnMainThread.MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Committed<T>>(error))
                select committed).Uninterrupted;

        static Fin<Committed<T>> Finish(uint document, uint serial, Fin<T> outcome, bool shared)
            => RhinoDoc.Live(document).Map(open => Complete(open, serial, outcome, shared))
                .IfNone(() => outcome.Map(static value => new Committed<T>(value, new Recording.Empty())));

        static Fin<Committed<T>> Complete(RhinoDoc open, uint serial, Fin<T> outcome, bool shared) {
            Fin<Unit> ended = Try.lift(() => Fault.Unless(
                open.CurrentUndoRecordSerialNumber != serial || open.EndUndoRecord(serial), RhinoReason.Declined, serial)).Run();
            return ended.MapFail(failure => outcome.Match(_ => failure, original => Error.Many(Seq(original, failure))))
                .Bind(_ => outcome.Match(
                    Succ: value => new Committed<T>(value,
                        !open.IsClosing && open.GetUndoRecords().Any(record => record.SerialNumber == serial) ? new Recording.Own(serial) : new Recording.Empty()),
                    Fail: Rejected));

            Fin<Committed<T>> Rejected(Error original)
                => (shared ? Fin.Succ(unit) : Try.lift(() => Rollback(open, serial)).Run())
                    .MapFail(failure => Error.Many(Seq(original, failure)))
                    .Bind(_ => Fin.Fail<Committed<T>>(original));
        }
    }

    private static Fin<Unit> Rollback(RhinoDoc doc, uint serial) {
        return doc is { IsClosing: false, UndoActive: false, RedoActive: false, CurrentUndoRecordSerialNumber: 0u }
            && doc.GetUndoRecords() is [{ SerialNumber: var head }, ..] && head == serial
            ? Reverted()
            : unit;

        Fin<Unit> Reverted() {
            uint document = doc.RuntimeSerialNumber;
            bool redoEmpty = doc.GetRedoRecords().Length is 0;
            return UndoRecords.Step(doc, doc.Undo, serial).Map(_ => RhinoDoc.Live(document)
                .Filter(open => redoEmpty && open.CurrentUndoRecordSerialNumber is 0u && open.GetRedoRecords() is [_])
                .Iter(static open => open.ClearRedoRecords()));
        }
    }

    // --- [FOLLOWING]

    [Description("Raised right before an undo step closes, of a command, a script or a commit. What is written then belongs to that step")]
    public static HostEvent<Unit> Closing(RhinoDoc doc)
        => DocumentEvents.UndoRedone.In(doc).Choose(static raised => Conversions.Present(raised.Change.IsBeforeEndRecording, unit));

    [Description("""
        Runs a change over whatever an edit touched, as the last part of the undo step of that edit. What is touched while no step is open waits for the next turn and gets a step of this name.
        A refused change is told and leaves the edit standing. Undo and redo run nothing, and neither does what the change touches itself
        """)]
    public static IO<Unit> Follow<T>(RhinoDoc doc, string name, HostEvent<T> touched, Func<Seq<T>, IO<Unit>> change)
        => Scopes.Attached(
            from pending in atomIO(Seq<T>())
            let cleared = pending.SwapIO(static _ => []).Map(unit)
            let followed = pending.ValueIO.Bind(rows => when(!rows.IsEmpty, cleared >> Commit(doc, name, change(rows).Ensuring(cleared))).As())
            from gathered in touched.Subscribe(row => Conversions.Present(doc is { UndoActive: false, RedoActive: false }, unit).Iter(_ => ignore(pending.Swap(rows => rows.Add(row)))))
            from closed in Closing(doc).Within(_ => followed)
            from later in touched.PerTurn(unit, static (_, _) => unit).Within(_ => when(IO.lift(() => !doc.UndoRecordingIsActive), followed).As())
            select unit);

    // --- [REDRAW]

    public static IO<T> Drawn<T>(RhinoDoc doc, Redraw redraw, IO<T> body) {
        return redraw switch {
            Redraw.Silent => body,
            Redraw.View view => WithRedraw(_ => IO.lift(view.Target.Redraw)),
            Redraw.AllViews all => WithRedraw(open => IO.lift(() => open.Views.Redraw(all.Deferred))),
            Redraw.Overlays overlays => WithRedraw(open => RedrawOverlays(open, overlays.Target)),
            Redraw.Suppressed suppressed => IO.env.Bind(scope => WithoutRedraw(scope, suppressed)),
        };

        IO<T> WithRedraw(Func<RhinoDoc, IO<Unit>> repaint) {
            return IO.lift(() => doc.RuntimeSerialNumber).OnMainThread.Bind(Ensure);

            IO<T> Ensure(uint serial) => body.Ensuring(Found(serial).Bind(live => live.Map(repaint).IfNone(unitIO)).OnMainThread);
        }

        static IO<Unit> RedrawOverlays(RhinoDoc open, Option<RhinoView> target)
            => IO.lift(() => target.Match(Some: static view => Seq(view), None: () => toSeq(open.Views.GetViewList(ViewTypeFilter.All)))
                .Iter(static view => view.RedrawOverlays()));

        IO<T> WithoutRedraw(EnvIO scope, Redraw.Suppressed suppressed) {
            IO<T> work = IO.liftVAsync(() => body.RunAsync(scope));
            IO<(uint Serial, bool Enabled)> read = IO.lift(() => (doc.RuntimeSerialNumber, doc.Views.RedrawEnabled));
            IO<Unit> disable = IO.lift(() => doc.Views.EnableRedraw(enable: false, redrawDocument: false, redrawLayers: false));
            return read.OnMainThread.Bind(prior => {
                K<IO, Unit> Finish(Fin<T> outcome)
                    => Found(prior.Serial).Bind(live => live.Match(
                        Some: open => {
                            Action enable = () => open.Views.EnableRedraw(prior.Enabled, redrawDocument: false, suppressed.RepaintLayers);
                            Action repaint = () => open.Views.Redraw(suppressed.Deferred);
                            return prior.Enabled && outcome.IsSucc
                                ? Calls.Each(Seq(IO.lift(enable), IO.lift(repaint))).Map(unit)
                                : IO.lift(enable);
                        },
                        None: static () => unitIO)).OnMainThread;

                return disable.OnMainThread.Bind(_ => work.Ensuring(Finish));
            }).Uninterrupted;
        }
    }

    private static IO<Option<RhinoDoc>> Found(uint serial) => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread;
}
