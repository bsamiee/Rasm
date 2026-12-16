using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DeletedObjects { Retain, Purge }

// --- [MODELS] --------------------------------------------------------------------------

public closed record UndoPurge {
    public sealed record Records(DeletedObjects Deleted, Option<uint> Before = default) : UndoPurge;

    public sealed record Redo : UndoPurge;

    public sealed record Memory(uint Kept, nuint Budget) : UndoPurge;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UndoRecords {

    // --- [READS]

    public static IO<(Seq<UndoRecordEntry> Undoable, Seq<UndoRecordEntry> Redoable, Option<string> Current)> Read(RhinoDoc doc)
        => IO.lift(() => (toSeq(doc.GetUndoRecords()), toSeq(doc.GetRedoRecords()), Conversions.Present(doc.CurrentUndoRecordDescription))).OnMainThread;

    // --- [STEPS]

    public static IO<Unit> Undo(RhinoDoc doc, Option<uint> through = default) => Stepped(doc, doc.Undo, doc.GetUndoRecords, through);

    public static IO<Unit> Redo(RhinoDoc doc, Option<uint> through = default) => Stepped(doc, doc.Redo, doc.GetRedoRecords, through);

    public static IO<Unit> Describe(RhinoDoc doc, string description) => Products.Accepted(() => doc.SetCurrentUndoRecordDescription(description)).OnMainThread;

    private static IO<Unit> Stepped(
        RhinoDoc doc, Func<bool> step, Func<UndoRecordEntry[]> pending, Option<uint> through, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => IO.lift(() => through.Match(
                Some: serial => Conversions.Present(System.Array.FindIndex(pending(), entry => entry.SerialNumber == serial))
                    .ToFin(Fault.Of(RhinoReason.Missing, serial)),
                None: static () => Fin.Succ(0)))
            .Bind(IO<Unit> (int last) => toSeq(Enumerable.Range(0, last + 1)).FoldM(unit, IO<Unit> (Unit _, int index) =>
                from moved in IO.lift(Fin<Unit> () => Fault.Unless(step(), RhinoReason.Declined, (member, line), index))
                let open = Conversions.Present(doc.CurrentUndoRecordSerialNumber)
                from closed in open.Traverse((uint serial) => IO.lift(Fin<Unit> () => Fault.Unless(doc.EndUndoRecord(serial), RhinoReason.Declined, serial))).As()
                select unit))
            .Uninterrupted.OnMainThread;

    // --- [PURGES]

    public static unsafe IO<(int Removed, Option<nuint> Remaining)> Purge(RhinoDoc doc, UndoPurge purge)
        => (purge switch {
            UndoPurge.Records records => Cleared(() => doc.GetUndoRecords().Length, () => records.Before.Match(
                Some: serial => { doc.ClearUndoRecords(serial, records.Deleted == DeletedObjects.Purge); },
                None: () => { doc.ClearUndoRecords(records.Deleted == DeletedObjects.Purge); })),
            UndoPurge.Redo => Cleared(() => doc.GetRedoRecords().Length, doc.ClearRedoRecords),
            UndoPurge.Memory memory => IO.lift(() => Native.Value<rhino_undo_result>(doc.RuntimeSerialNumber, result =>
                    DocumentNative.rhino_undo_cull(doc.RuntimeSerialNumber, memory.Kept, memory.Budget, result)))
                .Map(static result => (result.records_removed, Some(result.remaining_bytes))),
        }).OnMainThread;

    private static IO<(int Removed, Option<nuint> Remaining)> Cleared(Func<int> count, Action clear)
        => IO.lift(() => {
            int prior = count();
            clear();
            return (prior - count(), Option<nuint>.None);
        });

    // --- [CUSTOM]

    public static IO<Unit> Register(RhinoDoc doc, string description, IO<Unit> undo, IO<Unit> redo)
        => Products.Accepted(() => doc.AddCustomUndoEvent(description, (_, args) => ignore(Session.Run(undo >> Register(args.Document, description, redo, undo))))).OnMainThread;

    public static IO<Unit> Write<T>(RhinoDoc doc, string description, IO<T> read, Func<T, IO<Unit>> write, T next)
        => from prior in read
           let forward = write(next)
           from registered in Register(doc, description, write(prior), forward)
           from written in forward
           select written;
}
