using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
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

    public Option<ObjectTarget> Objects { get; init; }
    public bool FailOnSkipped { get; init; }

    private IO<Guid> Located(RhinoDoc doc) => Id.Match(Some: IO.pure, None: () => IO.lift(() => Conversions.Present(doc.NamedPositions.Id(Name)).ToFin(Fault.Of(RhinoReason.Missing, Name))));
    private static IO<Unit> Deleted(RhinoDoc doc, Guid id) => Calls.Accepted(() => doc.NamedPositions.Delete(id));

    private static IO<DocumentHold> Placed(RhinoDoc doc, Seq<Guid> objects)
        => objects.Distinct().Strict() switch {
            { IsEmpty: true } => IO.pure(DocumentHold.Empty),
            var held => from name in IO.lift(Aside)
                        from id in IO.lift(() => Conversions.Present(doc.NamedPositions.Save(name, held)).ToFin(Fault.Of(RhinoReason.Declined, name)))
                        select DocumentHold.Temporary(IO.lift(() => doc.IsLive && doc.NamedPositions.Id(name) == id),
                            Calls.Accepted(() => doc.NamedPositions.Restore(id)), Deleted(doc, id)),
        };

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

    public IO<Seq<(Guid ObjectId, Transform Placement, bool Skipped)>> Placements(RhinoDoc doc)
        => Located(doc).Bind(id => IO.lift(() => Calls.Each(Conversions.Rows(doc.NamedPositions.Objects(id)), (found, index) => {
            Transform placement = Transform.Unset;
            return Fault.Unless(doc.NamedPositions.ObjectXform(id, found, ref placement), RhinoReason.Missing, found.Id, index)
                .Map(_ => (ObjectId: found.Id, Placement: placement, Skipped: found.HasHistoryRecord()));
        }))).OnMainThread;

    public override IO<Seq<Guid>> ObjectIds(RhinoDoc doc) => Located(doc).Bind(id => IO.lift(() => Conversions.Rows(doc.NamedPositions.ObjectIds(id)))).OnMainThread;
}

public sealed record SelectionState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() =>
        toSeq(Names(doc).Distinct(StringComparer.OrdinalIgnoreCase)).Map<NamedState>(static name => new SelectionState(name)).Strict())) {
        Marks = HostEvent.Empty<uint>(),
        RecordsRename = true,
        Accepts = static name => !name.Contains("::", StringComparison.Ordinal),
        Hold = static (doc, _) =>
            from held in SelectionSet.Read(doc)
            from grips in Enabled(doc)
            select new DocumentHold(Enabled(doc).Bind(current => (grips + current).Keys
                .Where(id => grips.Find(id) != current.Find(id))
                .Select(id => ObjectGrips.Show(doc, new ObjectTarget.Ids([id]), grips.Find(id).IfNone(static () => new GripSet.Off())).Map(unit))
                .RunEvery()).Ensuring(held.Select(doc, SelectionChange.Replace))),
    };

    public Option<SelectionSet> Members { get; init; }
    public SelectionChange Change { get; init; } = SelectionChange.Replace;

    private static Seq<string> Names(RhinoDoc doc) => Conversions.Rows(doc.NamedSelections.Names);
    private Option<string> Listed(RhinoDoc doc) => Names(doc).Find(held => Table.Names.Equals(held, Name));

    private static IO<HashMap<Guid, GripSet>> Enabled(RhinoDoc doc)
        => new ObjectTarget.Where(ObjectTarget.All.InSpace(ActiveSpace.None), static owner => owner.GripsOn)
            .In(doc).Map(static owners => toHashMap(owners.Map(static owner => (owner.Id, GripSet.Of(owner))))).OnMainThread;

    private IO<Seq<ObjRef>> Stored(RhinoDoc doc)
        => Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(Name)) switch {
            { IsEmpty: true } when Listed(doc).IsNone => Fin.Fail<Seq<ObjRef>>(Fault.Of(RhinoReason.Missing, Name)),
            var rows => rows,
        }));

    // --- [READS]

    public IO<SelectionSet> Read(RhinoDoc doc) => Table.Held(doc, Stored(doc).Bind(static rows => SelectionSet.Of(rows)).Bracket());

    public override IO<Seq<Guid>> ObjectIds(RhinoDoc doc)
        => Read(doc).Map(static held => (held.Objects.Map(static row => row.Id) + held.SubObjects.Map(static row => row.ObjectId)
            + held.Grips.Map(static row => row.Grip.OwnerId)).Distinct().Strict());

    // --- [STATES]

    protected override IO<Unit> SaveCore(RhinoDoc doc) {
        return Wanted(doc).Bind(members => EditTransaction.Held(Kept(doc), Change.Map(
            replace: members.Referenced(doc, Save),
            include: members.Referenced(doc, rows => Calls.Accepted(() => doc.NamedSelections.Append(Name, rows))),
            exclude: Stored(doc).Bind(stored => Save(Beyond(members, stored))).Bracket(),
            toggle: Stored(doc).Bind(stored => SelectionSet.Of(stored).Bind(held =>
                members.Referenced(doc, rows => Save(Beyond(members, stored) + Beyond(held, rows))))).Bracket())));

        IO<Unit> Save(Seq<ObjRef> rows) => Calls.Accepted(() => doc.NamedSelections.Save(Name, rows));
    }

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => Change == SelectionChange.Replace
            ? IO.lift(() => Fault.Unless(doc.NamedSelections.Select(Name) > 0, RhinoReason.Missing, Name))
            : Stored(doc).Bind(static rows => SelectionSet.Of(rows)).Bind(members => members.Select(doc, Change)).Bracket();

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to) => Calls.Accepted(() => doc.NamedSelections.Rename(from, to));
    protected override IO<Unit> DeleteCore(RhinoDoc doc)
        => SetAside(doc, name => Names(doc).Exists(held => Table.Names.Equals(held, name)), name => Calls.Accepted(() => doc.NamedSelections.Delete(name)));

    protected internal override IO<bool> Matches(RhinoDoc doc)
        => Change != SelectionChange.Replace
            ? IO.pure(value: false)
            : from wanted in Wanted(doc)
              from held in Read(doc)
              select held.Members == wanted.Members;

    private static Seq<ObjRef> Beyond(SelectionSet named, Seq<ObjRef> rows) {
        (HashSet<Guid> owners, HashSet<(Guid, ComponentIndex)> parts, HashSet<GripReference> grips) = named.Members;
        return rows.Filter(row => !owners.Contains(row.ObjectId) && !parts.Contains((row.ObjectId, row.GeometryComponentIndex))
            && !(row.Object() is GripObject grip && (owners.Contains(grip.OwnerId) || GripReference.Of(grip).Exists(grips.Contains)))).Strict();
    }

    private IO<SelectionSet> Wanted(RhinoDoc doc) => Members.Match(Some: IO.pure, None: () => SelectionSet.Read(doc));

    private IO<DocumentHold> Kept(RhinoDoc doc)
        => IO.lift(() => Listed(doc)).Bind(found => found.Match(
            Some: original => Stored(doc).Map(held => new DocumentHold(Calls.Accepted(() => doc.NamedSelections.Save(original, held)))),
            None: () => IO.pure(new DocumentHold(when(IO.lift(() => Listed(doc).IsSome), Calls.Accepted(() => doc.NamedSelections.Delete(Name))).As()))));
}
