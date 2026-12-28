using System.ComponentModel;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PositionState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() =>
        Conversions.Rows(doc.NamedPositions.Ids).Map<NamedState>(id => new PositionState(doc.NamedPositions.Name(id)) { Id = Some(id) }).Strict())) {
        RecordsRename = true,
        Hold = static (doc, _) => IO.lift(() => Conversions.Rows(doc.NamedPositions.Ids).Bind(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id)))).Bind(objects => Placed(doc, objects)),
    };

    [Description("Saves these objects, or those the state already holds when none are named")]
    public Option<ObjectTarget> Objects { get; init; }

    [Description("Refuses to restore while an object made by history would stay where it is, as Rhino leaves those out")]
    public bool FailOnSkipped { get; init; }

    // --- [STATES]

    protected override IO<Unit> SaveCore(RhinoDoc doc)
        => from held in IO.lift(() => Conversions.Present(doc.NamedPositions.Id(Name)).Map(id => (Id: id, Objects: toHashSet(doc.NamedPositions.ObjectIds(id)))))
           from wanted in Objects.Match(
               Some: target => target.In(doc).Map(static found => toHashSet(found.Map(static item => item.Id))),
               None: () => IO.lift(held.Map(static row => row.Objects).ToFin(Fault.Of(RhinoReason.Missing, Name))))
           from saved in held.Filter(row => EditTransaction.OwnsRecord && row.Objects.IsSubsetOf(wanted)).Match(
               Some: row => Updated(doc, row.Id, wanted.Except(row.Objects)),
               None: () => held.Traverse(row => new PositionState(doc.NamedPositions.Name(row.Id)) { Id = Some(row.Id) }.DeleteCore(doc)).As().Map(unit)
                   >> EditTransaction.Created(
                       IO.lift(() => Conversions.Present(doc.NamedPositions.Save(Name, wanted)).ToFin(Fault.Of(RhinoReason.Declined, Name))), id => Deleted(doc, id)).Map(unit))
           select saved;

    private IO<Unit> Updated(RhinoDoc doc, Guid id, HashSet<Guid> added)
        => unless(added.IsEmpty, Calls.Accepted(() => doc.NamedPositions.Append(id, added))).As()
            >> Calls.Accepted(() => doc.NamedPositions.Update(id))
            >> unless(IO.lift(() => StringComparer.Ordinal.Equals(doc.NamedPositions.Name(id), Name)), Calls.Accepted(() => doc.NamedPositions.Rename(id, Name))).As();

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => when(FailOnSkipped, Placements(doc).Map(static held => held.Filter(static item => item.Skipped).Map(static item => item.ObjectId).Strict())
                .Bind(skipped => IO.lift(() => Fault.Unless(skipped.IsEmpty, RhinoReason.Declined, (Name, Skipped: skipped))))).As()
            >> Located(doc).Bind(id => Calls.Accepted(() => doc.NamedPositions.Restore(id)));

    protected override IO<Unit> Restored(RhinoDoc doc) => RestoreCore(doc);

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to) => Calls.Accepted(() => doc.NamedPositions.Rename(from, to));

    protected override IO<Unit> DeleteCore(RhinoDoc doc)
        => Located(doc).Bind(id => SetAside(doc, name => doc.NamedPositions.Id(name) == id, _ => Deleted(doc, id)));

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => ObjectIds(doc).Bind(objects => Placed(doc, objects));

    // --- [OBJECTS]

    [Description("Lists each object with where the state puts it, and whether Rhino leaves it out of a restore")]
    public IO<Seq<(Guid ObjectId, Transform Placement, bool Skipped)>> Placements(RhinoDoc doc)
        => Located(doc).Bind(id => IO.lift(() => Calls.Each(Conversions.Rows(doc.NamedPositions.Objects(id)), (found, index) => {
            Transform placement = Transform.Unset;
            return Fault.Unless(doc.NamedPositions.ObjectXform(id, found, ref placement), RhinoReason.Missing, found.Id, index)
                .Map(_ => (ObjectId: found.Id, Placement: placement, Skipped: found.HasHistoryRecord()));
        }))).OnMainThread;

    public override IO<Seq<Guid>> ObjectIds(RhinoDoc doc) => Located(doc).Bind(id => IO.lift(() => Conversions.Rows(doc.NamedPositions.ObjectIds(id)))).OnMainThread;

    private IO<Guid> Located(RhinoDoc doc) => Id.Match(Some: IO.pure, None: () => IO.lift(() => Conversions.Present(doc.NamedPositions.Id(Name)).ToFin(Fault.Of(RhinoReason.Missing, Name))));

    private static IO<Unit> Deleted(RhinoDoc doc, Guid id) => Calls.Accepted(() => doc.NamedPositions.Delete(id));

    private static IO<DocumentHold> Placed(RhinoDoc doc, Seq<Guid> objects)
        => objects.Distinct().Strict() switch {
            { IsEmpty: true } => IO.pure(DocumentHold.Empty),
            var held => from name in IO.lift(Aside)
                        from id in IO.lift(() => Conversions.Present(doc.NamedPositions.Save(name, held)).ToFin(Fault.Of(RhinoReason.Declined, name)))
                        select new DocumentHold(Calls.Accepted(() => doc.NamedPositions.Restore(id)), when(IO.lift(() => doc.IsLive), Deleted(doc, id)).As()),
        };
}

public sealed record SelectionState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() =>
        toSeq(Names(doc).Distinct(StringComparer.OrdinalIgnoreCase)).Map<NamedState>(static name => new SelectionState(name)).Strict())) {
        Marks = HostEvent.Empty<uint>(),
        RecordsRename = true,
        Accepts = static name => !name.Contains("::", StringComparison.Ordinal),
        Hold = static (doc, _) => SelectionSet.Read(doc).Map(held => new DocumentHold(held.Select(doc, SelectionChange.Replace))),
    };

    [Description("Saves these members, or what is selected when none are named")]
    public Option<SelectionSet> Members { get; init; }

    [Description("Replaces, adds to or takes from the stored members on a save, and from the current selection on a restore")]
    public SelectionChange Change { get; init; } = SelectionChange.Replace;

    // --- [STATES]

    protected override IO<Unit> SaveCore(RhinoDoc doc)
        => Wanted(doc).Bind(members => EditTransaction.Held(Kept(doc), Change.Map(
            replace: members.Referenced(doc, rows => Calls.Accepted(() => doc.NamedSelections.Save(Name, rows))),
            include: members.Referenced(doc, rows => Calls.Accepted(() => doc.NamedSelections.Append(Name, rows))),
            exclude: Stored(doc).Bind(stored => Calls.Accepted(() => doc.NamedSelections.Save(Name, Beyond(members, stored)))).Bracket(),
            toggle: Read(doc).Bind(held => members.Referenced(doc, rows => Stored(doc).Bind(stored =>
                Calls.Accepted(() => doc.NamedSelections.Save(Name, Beyond(members, stored) + Beyond(held, rows)))))))));

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => Change == SelectionChange.Replace
            ? IO.lift(() => doc.NamedSelections.Select(Name) is 0 ? ignore(doc.Objects.UnselectAll()) : unit)
            : Read(doc).Bind(members => members.Select(doc, Change));

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to) => Calls.Accepted(() => doc.NamedSelections.Rename(from, to));

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => EditTransaction.Held(Kept(doc), Calls.Accepted(() => doc.NamedSelections.Delete(Name)));

    protected internal override IO<bool> Matches(RhinoDoc doc)
        => Change != SelectionChange.Replace
            ? IO.pure(value: false)
            : from wanted in Wanted(doc)
              from held in Read(doc)
              select held.Members == wanted.Members;

    // --- [MEMBERS]

    public IO<SelectionSet> Read(RhinoDoc doc)
        => Stored(doc)
            .Map(static references => references.Fold(SelectionSet.Empty, static (held, row) => row.Object() switch {
                GripObject grip => held with { Grips = held.Grips + GripReference.Of(grip).Map(static found => (found, ObjectSelection.Persistent)).ToSeq() },
                _ when row.GeometryComponentIndex is var part && !part.IsUnset() => held with { SubObjects = held.SubObjects.Add((row.ObjectId, part, ObjectSelection.Persistent)) },
                _ => held with { Objects = held.Objects.Add((row.ObjectId, ObjectSelection.Persistent)) },
            }))
            .Bracket().OnMainThread;

    public override IO<Seq<Guid>> ObjectIds(RhinoDoc doc)
        => Read(doc).Map(static held => (held.Objects.Map(static row => row.Id) + held.SubObjects.Map(static row => row.ObjectId)
            + held.Grips.Map(static row => row.Grip.OwnerId)).Distinct().Strict());

    private static Seq<ObjRef> Beyond(SelectionSet named, Seq<ObjRef> rows) {
        (HashSet<Guid> owners, HashSet<(Guid, ComponentIndex)> parts, HashSet<GripReference> grips) = named.Members;
        return rows.Filter(row => !owners.Contains(row.ObjectId) && !parts.Contains((row.ObjectId, row.GeometryComponentIndex))
            && !(row.Object() is GripObject grip && (owners.Contains(grip.OwnerId) || GripReference.Of(grip).Exists(grips.Contains)))).Strict();
    }

    private IO<SelectionSet> Wanted(RhinoDoc doc) => Members.Match(Some: IO.pure, None: () => SelectionSet.Read(doc));

    private static Seq<string> Names(RhinoDoc doc) => Conversions.Rows(doc.NamedSelections.Names);

    private Option<string> Listed(RhinoDoc doc) => Names(doc).Find(held => Table.Names.Equals(held, Name));

    private IO<Seq<ObjRef>> Stored(RhinoDoc doc)
        => Scopes.Acquired(IO.lift(() => Listed(doc).ToFin(Fault.Of(RhinoReason.Missing, Name)).Map(held => Conversions.Rows(doc.NamedSelections.Objects(held)))));

    private IO<DocumentHold> Kept(RhinoDoc doc)
        => IO.lift(() => Listed(doc)).Bind(found => found.Match(
            Some: original => Scopes.Owned(Stored(doc)).Map(held => new DocumentHold(Calls.Accepted(() => doc.NamedSelections.Save(original, held.Value)), held.Release)),
            None: () => IO.pure(new DocumentHold(when(IO.lift(() => Listed(doc).IsSome), Calls.Accepted(() => doc.NamedSelections.Delete(Name))).As()))));
}
