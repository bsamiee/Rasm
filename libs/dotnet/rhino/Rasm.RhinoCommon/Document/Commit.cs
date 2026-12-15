using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rhino;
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
        => IO.liftVAsync(environment => redraw.Switch(
            (Document: doc, Body: body.Scoped(environment)),
            silent: static (state, _) => state.Body,
            view: static (state, view) => state.Body.Finally(IO.lift(view.Target.Redraw)),
            allViews: static (state, all) => state.Body.Finally(IO.lift(() => state.Document.Views.Redraw(all.Deferred))),
            suppressed: static (state, suppressed) => IO.lift(() => state.Document.Views.RedrawEnabled).Bind(prior =>
                (IO.lift(() => state.Document.Views.EnableRedraw(enable: false, redrawDocument: false, redrawLayers: false)) >> state.Body).Finally(Products.Each(Seq(
                    IO.lift(() => state.Document.Views.EnableRedraw(prior, redrawDocument: false, suppressed.RepaintLayers)),
                    when(prior, IO.lift(() => state.Document.Views.Redraw(suppressed.Deferred))).As()))))).RunAsync(CancellationToken.None));

    // --- [RECORDS]

    public static IO<Committed<T>> Commit<T>(RhinoDoc doc, string name, RedrawPolicy redraw, IO<T> body)
        => WithinRedraw(doc, redraw, IO.liftVAsync(environment =>
            (from begun in IO.lift(() =>
                Fault.Unless(doc.UndoRecordingEnabled, RhinoReason.Unavailable, nameof(RhinoDoc.UndoRecordingEnabled))
                    .Map(_ => Conversions.Present(doc.BeginUndoRecord(name))))
             from value in body.Scoped(environment).Catch(error => Reverted(doc, begun).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))
             from record in Ended(doc, begun)
             select new Committed<T>(value, record)).RunAsync(CancellationToken.None)));

    internal static IO<T> Joined<T>(RhinoDoc doc, string name, IO<T> body)
        => IO.lift(() => doc.UndoRecordingEnabled && !doc.UndoRecordingIsActive)
            .Bind(owns => owns ? Commit(doc, name, new RedrawPolicy.Silent(), body).Map(static committed => committed.Value) : body);

    public static IO<Unit> Undo(RhinoDoc doc) => Stepped(doc, doc.Undo);

    public static IO<Unit> Redo(RhinoDoc doc) => Stepped(doc, doc.Redo);

    private static IO<Unit> Stepped(RhinoDoc doc, Func<bool> step, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from stepped in Products.Accepted(step, member, line)
            from open in IO.lift(() => Conversions.Present(doc.CurrentUndoRecordSerialNumber))
            from closed in open.Traverse(serial => Products.Accepted(() => doc.EndUndoRecord(serial))).As()
            select unit).Uninterruptible();

    private static IO<Unit> Reverted(RhinoDoc doc, Option<uint> begun)
        => Ended(doc, begun).Bind(kept => when(kept.IsSome, Undo(doc) >> IO.lift(doc.ClearRedoRecords)).As());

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

    // --- [MEMORY]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<(int RecordsRemoved, nuint RemainingBytes)> CullUndo(RhinoDoc doc, uint minimum, nuint memoryBudget)
        => Native.Call<rasm_rhino_undo_cull>(doc.RuntimeSerialNumber, (_, result) =>
            NativeMethods.rasm_rhino_document_undo_cull(doc.RuntimeSerialNumber, minimum, memoryBudget, result))
            .Map(static result => (result.records_removed, result.remaining_bytes));
}
