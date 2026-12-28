using LanguageExt.ClassInstances;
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
        => Find(doc, address).Map(static group => {
            System.Collections.Specialized.NameValueCollection entries = group.GetUserStrings();
            return toHashMap<EqStringOrdinalIgnoreCase, string, string>(
                Conversions.Rows(entries.AllKeys).Choose(key => Optional(entries[key]).Map(value => (key, value))));
        }).OnMainThread;

    public static IO<Unit> WriteText(RhinoDoc doc, ComponentRef<Group> address, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>> edits)
        => Commits.Commit(doc, nameof(WriteText),
            Find(doc, address).Bind(group => {
                Guid id = group.Id;
                Seq<(string Key, Option<string> Value)> prior = edits.ToSeq().Map(entry => (entry.Key, Optional(group.GetUserString(entry.Key)))).Strict();
                return EditTransaction.Recorded(unitIO, _ => Find(doc, id).Bind(live => Texts(live, prior))) >> Texts(group, edits.ToSeq());
            }), new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    private static IO<Unit> Texts(Group group, Seq<(string Key, Option<string> Value)> edits)
        => IO.lift(() => Calls.Each(edits, (entry, index) => entry.Value.Match(
            Some: value => Fault.Unless(group.SetUserString(entry.Key, value), RhinoReason.Unwritable, entry.Key, index),
            None: () => Fault.Unless(group.GetUserString(entry.Key) is null || group.DeleteUserString(entry.Key), RhinoReason.Unwritable, entry.Key, index)))).Map(unit);

    // --- [WRITES]

    public static IO<Group> Put(RhinoDoc doc, ComponentRef<Group> address, GroupSpec spec)
        => Commits.Commit(doc, nameof(Put),
            spec.Resolve(doc).Bind(members => address.Put(
                Find(doc, address), TryFind(doc, address), group => Change(doc, group, spec.Name, members).IfNone(() => IO.pure(group)), _ => Added(doc, spec.Name, members))),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Group> Add(RhinoDoc doc, GroupSpec spec)
        => Commits.Commit(doc, nameof(Add), spec.Resolve(doc).Bind(members => Added(doc, spec.Name, members)), new Redraw.Silent())
            .Map(static committed => committed.Value).OnMainThread;

    public static IO<ComponentIdentity> Remove(RhinoDoc doc, ComponentRef<Group> address)
        => Commits.Commit(doc, nameof(Remove),
            Find(doc, address).Bind(group => {
                (ComponentIdentity identity, int index) = (ComponentIdentity.Of(group), group.Index);
                return EditTransaction.Keep(doc, Members(doc.Groups, group))
                    >> EditTransaction.Recorded(
                        IO.lift(() => Fault.Unless(doc.Groups.Delete(index), RhinoReason.Declined, identity)), _ => Calls.Accepted(() => doc.Groups.Undelete(index)))
                    .Map(_ => identity);
            }), new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Unit> Undelete(RhinoDoc doc, ComponentRef<Group> address)
        => Commits.Commit(doc, nameof(Undelete),
            IO.lift(() => doc.Groups).Bind(table => address.Find(table, deleted: true))
                .Bind(group => {
                    int index = group.Index;
                    return EditTransaction.Created(Calls.Accepted(() => doc.Groups.Undelete(index)), _ => Dropped(doc, [index]));
                }),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<HashMap<int, int>> RemapObjects(RhinoDoc doc, ObjectTarget targets)
        => Commits.Commit(doc, nameof(RemapObjects),
            from found in targets.In(doc)
            from kept in EditTransaction.Keep(doc, found.Map(static item => item.Id))
            from remapped in EditTransaction.Created(
                IO.lift(Fin<HashMap<int, int>> () => doc.Groups.RemapObjects(found, out System.Collections.Generic.Dictionary<int, int> map) >= 0
                    ? toHashMap(map.Select(static entry => (entry.Key, entry.Value)))
                    : Fault.Of(RhinoReason.Declined, targets)),
                map => Dropped(doc, toSeq(map.Values)))
            select remapped,
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<int> Act(RhinoDoc doc, ComponentRef<Group> address, GroupAct act)
        => Find(doc, address).Bind(group => EditTransaction.Keep(doc, Members(doc.Groups, group)) >> IO.lift(() => act.Run(doc.Groups, group.Index))).OnMainThread;

    public static IO<int> PurgeUnused(RhinoDoc doc) => IO.lift(doc.Groups.PurgeUnused).OnMainThread;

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

    private static Option<IO<Group>> Change(RhinoDoc doc, Group group, string name, Seq<Guid> members) {
        ComponentRef<Group> address = new ComponentRef<Group>(group.Id);
        bool rename = !ComponentRef.Names<Group>().Equals(group.Name, name);
        HashSet<Guid> wanted = toHashSet(members);
        HashSet<Guid> current = toHashSet(Members(doc.Groups, group));
        Seq<Guid> missing = members.Filter(id => !current.Contains(id)).Strict();
        Seq<Guid> extras = toSeq(current - wanted);
        return Conversions.Present(rename || !missing.IsEmpty || !extras.IsEmpty,
            from live in Find(doc, address)
            let index = live.Index
            let prior = live.Name
            from renamed in when(rename, EditTransaction.Recorded(
                Calls.Accepted(() => doc.Groups.ChangeGroupName(index, name)), _ => Calls.Accepted(() => doc.Groups.ChangeGroupName(index, prior)))).As()
            from added in when(!missing.IsEmpty, EditTransaction.Keep(doc, missing) >> Calls.Accepted(() => doc.Groups.AddToGroup(index, missing))).As()
            from dropped in when(!extras.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(extras),
                _ => [Step.Write<ObjectAttributes>(attributes => IO.lift(() => attributes.RemoveFromGroup(index)))], Some(ObjectModes.Ignored)).Map(unit)).As()
            from updated in Find(doc, address)
            select updated);
    }

    // --- [PLANS]

    public static IO<Seq<RowPlan<Group, GroupSpec>>> Plan(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => Planned(doc, groups, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict());

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => Planned(doc, groups, prune).Bind(edits => edits.IsEmpty
            ? IO.pure(new RowChanges())
            : Commits.Commit(doc, nameof(Reconcile), edits.MapM(static edit => edit.Write).Map(RowChanges.All), new Redraw.Silent())
                .Map(static committed => committed.Value)).OnMainThread;

    private static IO<Seq<(RowPlan<Group, GroupSpec> Step, IO<RowChanges> Write)>> Planned(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune)
        => (from plan in IO.lift(() => Fault.Unless(prune != Some(Prune.Purge), RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(Group))).Bind(_ =>
                RowPlan.Of(Conversions.Rows(doc.Groups).Filter(static row => !row.IsDeleted && !row.IsReference), groups,
                    static row => row.Name, static spec => spec.Name, ComponentRef.Names<Group>(), prune)))
            from edits in plan.MapM(step => step switch {
                RowPlan<Group, GroupSpec>.Create create => create.Spec.Resolve(doc).Map(ids => Some((Step: step,
                    Write: Added(doc, create.Spec.Name, ids).Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] })))),
                RowPlan<Group, GroupSpec>.Change change => change.Spec.Resolve(doc).Map(ids => Change(doc, change.Row, change.Spec.Name, ids)
                    .Map(write => (Step: step, Write: write.Map(static row => new RowChanges { Changed = [ComponentIdentity.Of(row)] })))),
                RowPlan<Group, GroupSpec>.Remove remove => IO.pure(Some((Step: step,
                    Write: Remove(doc, remove.Row.Id).Map(static id => new RowChanges { Removed = [id] })))),
                RowPlan<Group, GroupSpec>.Order => IO.fail<Option<(RowPlan<Group, GroupSpec> Step, IO<RowChanges> Write)>>(Fault.Of(RhinoReason.Unsupported, step)),
            })
            select edits.Somes().Strict()).OnMainThread;
}
