using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record UndoPurge {
    public sealed record All(bool DeletedObjects) : UndoPurge;

    public sealed record Before(uint Serial, bool DeletedObjects) : UndoPurge;

    public sealed record Redo : UndoPurge;

    public sealed record Memory(uint Kept, nuint Budget) : UndoPurge;
}

public sealed record UndoPurged(int Removed, Option<nuint> Remaining);

public sealed record UndoHistory(Seq<UndoRecordEntry> Undoable, Seq<UndoRecordEntry> Redoable, Option<string> Current);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class UndoRecords {

    // --- [READS]

    public static IO<UndoHistory> Read(RhinoDoc doc)
        => IO.lift(() => new UndoHistory(toSeq(doc.GetUndoRecords()), toSeq(doc.GetRedoRecords()), Conversions.Present(doc.CurrentUndoRecordDescription)));

    // --- [STEPS]

    public static IO<Unit> Undo(RhinoDoc doc, Option<uint> through = default) => Stepped(doc, doc.Undo, doc.GetUndoRecords, through);

    public static IO<Unit> Redo(RhinoDoc doc, Option<uint> through = default) => Stepped(doc, doc.Redo, doc.GetRedoRecords, through);

    public static IO<Unit> Describe(RhinoDoc doc, string description) => Products.Accepted(() => doc.SetCurrentUndoRecordDescription(description));

    private static IO<Unit> Stepped(
        RhinoDoc doc, Func<bool> step, Func<UndoRecordEntry[]> pending, Option<uint> through, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from listed in IO.lift(() => Fault.Unless(through.ForAll(serial => Pending(pending, serial)), RhinoReason.Missing, through))
            from stepped in (from moved in Products.Accepted(step, member, line)
                             from open in IO.lift(() => Conversions.Present(doc.CurrentUndoRecordSerialNumber))
                             from closed in open.Traverse(serial => Products.Accepted(() => doc.EndUndoRecord(serial))).As()
                             select unit).RepeatUntil(_ => through.ForAll(serial => !Pending(pending, serial)))
            select unit).Uninterrupted;

    private static bool Pending(Func<UndoRecordEntry[]> pending, uint serial) => toSeq(pending()).Exists(entry => entry.SerialNumber == serial);

    // --- [PURGES]

    public static unsafe IO<UndoPurged> Purge(RhinoDoc doc, UndoPurge purge)
        => purge switch {
            UndoPurge.All all => Cleared(() => doc.GetUndoRecords().Length, () => doc.ClearUndoRecords(all.DeletedObjects)),
            UndoPurge.Before before => Cleared(() => doc.GetUndoRecords().Length, () => doc.ClearUndoRecords(before.Serial, before.DeletedObjects)),
            UndoPurge.Redo => Cleared(() => doc.GetRedoRecords().Length, doc.ClearRedoRecords),
            UndoPurge.Memory memory => IO.lift(() => Native.Value<rasm_rhino_undo_result>(doc.RuntimeSerialNumber, result =>
                    DocumentNative.rasm_rhino_undo_cull(doc.RuntimeSerialNumber, memory.Kept, memory.Budget, result)))
                .Map(static result => new UndoPurged(result.records_removed, Some(result.remaining_bytes))),
        };

    private static IO<UndoPurged> Cleared(Func<int> count, Action clear) => IO.lift(count).Bind(held => IO.lift(clear).Map(_ => new UndoPurged(held - count(), None)));

    // --- [CUSTOM]

    public static IO<Unit> Register(RhinoDoc doc, string description, IO<Unit> undo, IO<Unit> redo)
        => Products.Accepted(() => doc.AddCustomUndoEvent(description, (_, args) => ignore(Session.Run(undo >> Register(args.Document, description, redo, undo)))));

    public static IO<Unit> Write<T>(RhinoDoc doc, string description, IO<T> read, Func<T, IO<Unit>> write, T next)
        => from prior in read
           from registered in Register(doc, description, write(prior), write(next))
           from written in write(next)
           select written;
}
