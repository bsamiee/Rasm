using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GroupAct {
    public static readonly GroupAct Hide = new(static (table, index) => table.Hide(index));
    public static readonly GroupAct Show = new(static (table, index) => table.Show(index));
    public static readonly GroupAct Lock = new(static (table, index) => table.Lock(index));
    public static readonly GroupAct Unlock = new(static (table, index) => table.Unlock(index));

    [UseDelegateFromConstructor]
    internal partial int Run(GroupTable table, int index);
}

public sealed record GroupSpec(string Name, ObjectTarget Members) {
    internal IO<Seq<Guid>> Resolve(RhinoDoc doc) => Members.In(doc).Map(static rows => rows.Map(static row => row.Id).Distinct().Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Groups {

    // --- [ROWS]

    public static IO<Option<Group>> TryFind(RhinoDoc doc, ComponentRef<Group> address)
        => IO.lift(() => doc.Groups).Bind(table => address.TryFind(table)).OnMainThread;

    public static IO<Group> Find(RhinoDoc doc, ComponentRef<Group> address)
        => IO.lift(() => doc.Groups).Bind(table => address.Find(table)).OnMainThread;

    public static IO<Seq<Guid>> Members(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Map(group => Members(doc.Groups, group)).OnMainThread;

    private static Seq<Guid> Members(GroupTable table, Group group)
        => Conversions.Rows(table.GroupMembers(group.Index)).Map(static row => row.Id).Strict();

    public static IO<int> ObjectCount(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Map(group => doc.Groups.GroupObjectCount(group.Index)).OnMainThread;

    public static IO<bool> IsDeleted(RhinoDoc doc, int index)
        => IO.lift(() => doc.Groups.IsDeleted(index)).OnMainThread;

    // --- [TEXT]

    public static IO<HashMap<EqStringOrdinalIgnoreCase, string, string>> ReadText(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Bind(static held => UserText.Read(held)).OnMainThread;

    public static IO<Unit> WriteText(RhinoDoc doc, ComponentRef<Group> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => Commits.Write(doc,
            from live in Find(doc, address)
            from held in UserText.Read(live)
            let id = live.Id
            from kept in EditTransaction.Recorded(unitIO, _ => Find(doc, id).Bind(row => UserText.Write(row,
                toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(edits.ToSeq().Map(entry => (entry.Key, held.Find(entry.Key)))))))
            from written in UserText.Write(live, edits)
            select written);

    // --- [WRITES]

    public static IO<Group> Put(RhinoDoc doc, ComponentRef<Group> address, GroupSpec spec)
        => Commits.Write(doc,
            spec.Resolve(doc).Bind(members => address.Put(
                Find(doc, address), TryFind(doc, address), held => Changed(doc, held, spec.Name, members).Map(changed => changed.IfNone(held)), _ => Added(doc, spec.Name, members))));

    public static IO<Group> Add(RhinoDoc doc, GroupSpec spec)
        => Commits.Write(doc, spec.Resolve(doc).Bind(members => Added(doc, spec.Name, members)));

    public static IO<ComponentIdentity> Remove(RhinoDoc doc, ComponentRef<Group> address)
        => Commits.Write(doc,
            Find(doc, address).Bind(group => {
                (ComponentIdentity identity, int index) = (ComponentIdentity.Of(group), group.Index);
                return EditTransaction.Keep(doc, Members(doc.Groups, group))
                    >> EditTransaction.Recorded(
                        IO.lift(() => Fault.Unless(doc.Groups.Delete(index), RhinoReason.Declined, identity)), _ => Calls.Accepted(() => doc.Groups.Undelete(index)))
                    .Map(_ => identity);
            }));

    public static IO<Unit> Undelete(RhinoDoc doc, ComponentRef<Group> address)
        => Commits.Write(doc,
            IO.lift(() => doc.Groups).Bind(table => address.Find(table, deleted: true))
                .Bind(group => {
                    int index = group.Index;
                    return EditTransaction.Created(Calls.Accepted(() => doc.Groups.Undelete(index)), _ => Dropped(doc, [index]));
                }));

    public static IO<HashMap<int, int>> RemapObjects(RhinoDoc doc, ObjectTarget targets)
        => Commits.Write(doc,
            from found in targets.In(doc)
            let members = found.Filter(static item => item.GroupCount > 0).Map(static item => item.Id).Strict()
            from remapped in found.Bind(Indices).Distinct().Strict().FoldM(HashMap<int, int>(),
                (held, source) => Copied(doc, source).Map(index => held.Add(source, index)))
            from moved in ObjectEdits.Attributes(doc, new ObjectTarget.Ids(members),
                item => [AttributeSteps.Groups(Indices(item).Map(source => remapped[source]))], Some(ObjectModes.Ignored))
            select remapped);

    private static Seq<int> Indices(RhinoObject item) => Conversions.Rows(item.GetGroupList());

    private static IO<int> Copied(RhinoDoc doc, int source)
        => from original in TryFind(doc, source)
           from index in EditTransaction.Created(
               IO.lift(() => Conversions.Present(doc.Groups.Add()).ToFin(Fault.Of(RhinoReason.Declined, source))), added => Dropped(doc, [added]))
           from copy in Find(doc, index)
           from text in original.Traverse(static known => UserText.Read(known)).As()
           from written in UserText.Write(copy, text.IfNone(HashMap<EqStringOrdinalIgnoreCase, string, string>()).Map(static value => Some(value)))
           select index;

    public static IO<int> Act(RhinoDoc doc, ComponentRef<Group> address, GroupAct act)
        => Commits.Write(doc, Find(doc, address).Bind(held => EditTransaction.Keep(doc, Members(doc.Groups, held)) >> IO.lift(() => act.Run(doc.Groups, held.Index))));

    private static IO<Group> Added(RhinoDoc doc, string name, Seq<Guid> members)
        => from kept in EditTransaction.Keep(doc, members)
           from index in EditTransaction.Created(
               IO.lift(() => Conversions.Present(doc.Groups.Add(name, members)).ToFin(Fault.Of(RhinoReason.Taken, name))), index => Dropped(doc, [index]))
           from added in Find(doc, index)
           let missing = toSeq(members.Except(Members(doc.Groups, added))).Strict()
           from joined in IO.lift(Fault.Unless(missing.IsEmpty, RhinoReason.Declined, (name, missing)))
           select added;

    private static IO<Unit> Dropped(RhinoDoc doc, Seq<int> indices)
        => IO.lift(() => Calls.Each(indices, (index, at) => Fault.Unless(doc.Groups.IsDeleted(index) || doc.Groups.Delete(index), RhinoReason.Declined, index, at))).Map(unit);

    private static (bool Renamed, Seq<Guid> Missing, Seq<Guid> Extras) Differences(RhinoDoc doc, Group live, string name, Seq<Guid> members) {
        Seq<Guid> held = Members(doc.Groups, live);
        return (!ComponentRef.Names<Group>().Equals(live.Name, name), toSeq(members.Except(held)).Strict(), toSeq(held.Except(members)).Strict());
    }

    private static IO<Option<Group>> Changed(RhinoDoc doc, Group live, string name, Seq<Guid> members) {
        (bool renamed, Seq<Guid> missing, Seq<Guid> extras) = Differences(doc, live, name, members);
        (Guid id, int index, string prior) = (live.Id, live.Index, live.Name);
        return renamed || !missing.IsEmpty || !extras.IsEmpty
            ? from titled in when(renamed, EditTransaction.Recorded(
                  Calls.Accepted(() => doc.Groups.ChangeGroupName(index, name)), _ => Calls.Accepted(() => doc.Groups.ChangeGroupName(index, prior)))).As()
              from added in when(!missing.IsEmpty, EditTransaction.Keep(doc, missing) >> Calls.Accepted(() => doc.Groups.AddToGroup(index, missing))).As()
              from dropped in when(!extras.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(extras),
                  _ => [Step.Write<ObjectAttributes>(attributes => IO.lift(() => attributes.RemoveFromGroup(index)))], Some(ObjectModes.Ignored)).Map(unit)).As()
              from updated in Find(doc, id)
              select Some(updated)
            : IO.pure(Option<Group>.None);
    }

    // --- [PLANS]

    public static IO<Seq<RowPlan<Group, GroupSpec>>> Plan(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => IO.lift(() => Fault.Unless(prune != Some(Prune.Purge), RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(Group))).Map(_ =>
                Conversions.Rows(doc.Groups).Filter(static row => !row.IsDeleted && !row.IsReference).Strict()))
            .Bind(rows => RowPlan.Of(rows, groups, static row => row.Name, static spec => spec.Name, ComponentRef.Names<Group>(), prune,
                (row, spec) => spec.Resolve(doc).Map(members => Differences(doc, row, spec.Name, members) is (false, { IsEmpty: true }, { IsEmpty: true }))))
            .OnMainThread;

    public static IO<RowChanges> Apply(RhinoDoc doc, Seq<RowPlan<Group, GroupSpec>> plan)
        => RowPlan.Apply(doc, plan,
            create: spec => spec.Resolve(doc).Bind(members => Added(doc, spec.Name, members)).Map(static row => ComponentIdentity.Of(row)),
            change: (row, spec) =>
                from live in Find(doc, row.Id)
                from members in spec.Resolve(doc)
                from changed in Changed(doc, live, spec.Name, members)
                select changed.Map(static made => ComponentIdentity.Of(made)),
            remove: (row, _) => Remove(doc, row.Id).Map(static identity => Some(identity))).OnMainThread;

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => Plan(doc, groups, prune).Bind(plan => Apply(doc, plan));
}
