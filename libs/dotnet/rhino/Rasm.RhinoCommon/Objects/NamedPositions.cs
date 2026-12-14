using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NamedPosition(Guid Id, string Name, Seq<(Guid ObjectId, Transform Xform)> Objects, Seq<Guid> Skipped);

public sealed record NamedPositionState(StateName Name, ObjectTarget Objects) : NamedState(NamedPositions.Table, Name) {
    internal override IO<NamedWrite> Save(RhinoDoc doc)
        => from objects in Objects.Objects(doc)
           from saved in IO.lift(() => NamedPositions.Saved(doc.NamedPositions, Name, toHashSet(objects.Map(static found => found.Id))))
           select NamedWrite.Undoable;
}

public sealed record NamedPositionRestore(StateName Name) : NamedRestore(NamedPositions.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from id in IO.lift(() => Conversions.Present(doc.NamedPositions.Id(Name)).ToFin(NamedPositions.Table.Missing(Name)))
           from restored in Products.Accepted(() => doc.NamedPositions.Restore(id))
           select NamedWrite.Undoable;
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class NamedPositions : NamedTable {

    // --- [ROWS]

    private NamedPositions() : base(StringComparer.Ordinal) { }

    public static NamedPositions Table { get; } = new();

    public static IO<Seq<NamedPosition>> Read(RhinoDoc doc)
        => IO.lift(() => Products.Each(Conversions.Rows(doc.NamedPositions.Ids), (id, _) => {
            Seq<RhinoObject> members = Conversions.Rows(doc.NamedPositions.Objects(id));
            return Products.Each(members, (found, index) => {
                Transform xform = Transform.Unset;
                return Fault.Unless(doc.NamedPositions.ObjectXform(id, found, ref xform), RhinoReason.Missing, found.Id, index).Map(_ => (ObjectId: found.Id, Xform: xform));
            }).Map(objects => new NamedPosition(
                id, doc.NamedPositions.Name(id), objects, members.Filter(static found => found.HasHistoryRecord()).Map(static found => found.Id).Strict()));
        }));

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedPositions.Ids).Map(id => new NamedEntry(Table, doc.NamedPositions.Name(id), Some(id))).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Located(doc, entry).Bind(id => Products.Accepted(() => doc.NamedPositions.Rename(id, name))).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Located(doc, entry).Bind(id => Products.Accepted(() => doc.NamedPositions.Delete(id))).Map(static _ => NamedWrite.Undoable);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) => Located(doc, entry).Map(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id))));

    private static IO<Guid> Located(RhinoDoc doc, NamedEntry entry)
        => IO.lift(() => (entry.Id || Conversions.Present(doc.NamedPositions.Id(entry.Name))).ToFin(Table.Missing(entry.Name)));

    // --- [HOLDS]

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => from members in IO.lift(() => toHashSet(Conversions.Rows(doc.NamedPositions.Ids).Bind(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id)))))
           from held in members.IsEmpty
               ? IO.pure(Option<Guid>.None)
               : IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedPositions.Save(Guid.NewGuid().ToString(), members))).Map(Some))
           select new NamedWrite(
               held.Traverse(id => Products.Accepted(() => doc.NamedPositions.Restore(id))).As().Map(unit),
               held.Traverse(id => Products.Accepted(() => doc.NamedPositions.Delete(id))).As().Map(unit));

    // --- [HOSTS]

    internal static Fin<Unit> Saved(NamedPositionTable table, string name, HashSet<Guid> wanted)
        => Conversions.Present(table.Id(name))
            .Map(id => (Id: id, Held: toHashSet(table.ObjectIds(id))))
            .Filter(row => row.Held.IsSubsetOf(wanted))
            .Match(
                Some: row => (wanted.Count == row.Held.Count ? unit : Fault.Unless(table.Append(row.Id, wanted.Except(row.Held)), RhinoReason.Declined, name))
                    .Bind(_ => Fault.Unless(table.Update(row.Id), RhinoReason.Declined, name)),
                None: () => Fault.Unless(table.Save(name, wanted) != Guid.Empty, RhinoReason.Declined, name));
}
