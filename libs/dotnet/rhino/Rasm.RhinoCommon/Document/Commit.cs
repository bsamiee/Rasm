using System.Runtime.CompilerServices;
using Rhino;
using Rhino.Commands;
using Rhino.Display;

namespace Rasm.RhinoCommon.Document;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record RedrawPolicy {
    public sealed record Silent() : RedrawPolicy;

    public sealed record View(RhinoView Target) : RedrawPolicy;

    public sealed record AllViews(bool Deferred) : RedrawPolicy;

    public sealed record Suppressed(bool Deferred, bool RepaintLayers) : RedrawPolicy;
}

public sealed record Committed<T>(T Value, Option<uint> Record);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Commits {

    // --- [REDRAW]

    public static IO<T> WithinRedraw<T>(RhinoDoc doc, RedrawPolicy redraw, IO<T> body)
        => IO.env.Bind(environment => redraw.Switch(
            (Document: doc, Body: body.Scoped(environment)),
            silent: static (state, _) => state.Body,
            view: static (state, view) => state.Body.Finally(IO.lift(view.Target.Redraw)),
            allViews: static (state, all) => state.Body.Finally(IO.lift(() => state.Document.Views.Redraw(all.Deferred))),
            suppressed: static (state, suppressed) => IO.lift(() => state.Document.Views.RedrawEnabled).Bind(prior =>
                (IO.lift(() => state.Document.Views.EnableRedraw(enable: false, redrawDocument: false, redrawLayers: false)) >> state.Body).Finally(Products.Each(Seq(
                    IO.lift(() => state.Document.Views.EnableRedraw(prior, redrawDocument: false, suppressed.RepaintLayers)),
                    when(prior, IO.lift(() => state.Document.Views.Redraw(suppressed.Deferred))).As()))))).Uninterruptible());

    // --- [RECORDS]

    public static IO<Committed<T>> Commit<T>(RhinoDoc doc, string name, RedrawPolicy redraw, IO<T> body)
        => WithinRedraw(doc, redraw, IO.env.Bind(IO<Committed<T>> (EnvIO environment) =>
            (from begun in IO.lift(() =>
                Fault.Unless(doc.UndoRecordingEnabled && (!Command.InCommand() || doc.UndoRecordingIsActive), RhinoReason.Unavailable, (doc.UndoRecordingEnabled, doc.UndoRecordingIsActive))
                    .Map(_ => Conversions.Present(doc.BeginUndoRecord(name))))
             from value in body.Scoped(environment).Catch(error => Reverted(doc, begun).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))
             from record in Ended(doc, begun)
             select new Committed<T>(value, record)).Uninterruptible()));

    internal static IO<T> Joined<T>(RhinoDoc doc, string name, IO<T> body)
        => IO.lift(() => doc.UndoRecordingEnabled && !doc.UndoRecordingIsActive && !Command.InCommand())
            .Bind(owns => owns ? Commit(doc, name, new RedrawPolicy.Silent(), body).Map(static committed => committed.Value) : body);

    public static IO<Unit> Step(RhinoDoc doc, Func<bool> step, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from stepped in Products.Accepted(step, member, line)
            from open in IO.lift(() => Conversions.Present(doc.CurrentUndoRecordSerialNumber))
            from closed in open.Traverse(serial => Products.Accepted(() => doc.EndUndoRecord(serial))).As()
            select unit).Uninterruptible();

    private static IO<Unit> Reverted(RhinoDoc doc, Option<uint> begun)
        => Ended(doc, begun).Bind(kept => when(kept.IsSome, Step(doc, doc.Undo) >> IO.lift(doc.ClearRedoRecords)).As());

    private static IO<Option<uint>> Ended(RhinoDoc doc, Option<uint> begun)
        => begun.Traverse(serial => Products.Accepted(() => doc.EndUndoRecord(serial))).As()
            .Bind(_ => IO.lift(() => begun.Filter(serial => Latest(doc) == Some(serial))));

    internal static Option<uint> Latest(RhinoDoc doc) => doc.GetUndoRecords() is [{ SerialNumber: var serial }, ..] ? Some(serial) : None;

    // --- [CUSTOM]

    public static IO<Unit> Register(RhinoDoc doc, string description, IO<Unit> undo, IO<Unit> redo)
        => Products.Accepted(() => doc.AddCustomUndoEvent(description, (_, args) => Session.Run(undo >> Register(args.Document, description, redo, undo))));

    public static IO<Unit> Undoable<T>(RhinoDoc doc, string description, IO<T> read, Func<T, IO<Unit>> write, T next)
        => from prior in read
           from registered in Register(doc, description, write(prior), write(next))
           from written in write(next)
           select written;
}
