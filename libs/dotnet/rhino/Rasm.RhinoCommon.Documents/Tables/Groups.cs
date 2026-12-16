using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GroupSpec(string Name, ObjectTarget Members) {
    internal IO<Seq<Guid>> Resolve(RhinoDoc doc) => Members.In(doc).Map(static rows => rows.Map(static row => row.Id).Distinct().Strict());
}

[SmartEnum]
public sealed partial class GroupAct {
    public static readonly GroupAct Hide = new(static (table, index) => table.Hide(index));
    public static readonly GroupAct Show = new(static (table, index) => table.Show(index));
    public static readonly GroupAct Lock = new(static (table, index) => table.Lock(index));
    public static readonly GroupAct Unlock = new(static (table, index) => table.Unlock(index));

    [UseDelegateFromConstructor]
    internal partial int Run(GroupTable table, int index);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Groups {

    // --- [ROWS]

    public static IO<Group> Find(RhinoDoc doc, ComponentRef<Group> address) => IO.lift(() => doc.Groups).Bind(table => address.Find(table)).OnMainThread;

    public static IO<Seq<Guid>> Members(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Map(group => Members(doc.Groups, group)).OnMainThread;

    private static Seq<Guid> Members(GroupTable table, Group group) => Conversions.Rows(table.GroupMembers(group.Index)).Map(static row => row.Id).Strict();

    public static IO<int> Act(RhinoDoc doc, ComponentRef<Group> address, GroupAct act)
        => Find(doc, address).Map(group => act.Run(doc.Groups, group.Index)).OnMainThread;

    public static IO<int> PurgeUnused(RhinoDoc doc) => IO.lift(() => doc.Groups.PurgeUnused()).OnMainThread;

    // --- [WRITES]

    public static IO<Group> Put(RhinoDoc doc, Option<ComponentRef<Group>> address, GroupSpec spec)
        => spec.Resolve(doc).Bind(members => address.Match(
            Some: held => held.Put(Find(doc, held), group => Change(doc, group, spec.Name, members).IfNone(() => IO.pure(group)), _ => Added(doc, spec.Name, members)),
            None: () => Added(doc, spec.Name, members))).OnMainThread;

    public static IO<ComponentIdentity> Remove(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Bind(group => IO.lift(() => {
            ComponentIdentity identity = ComponentIdentity.Of(group);
            return Fault.Unless(doc.Groups.Delete(group.Index), RhinoReason.Declined, identity).Map(_ => identity);
        })).OnMainThread;

    private static IO<Group> Added(RhinoDoc doc, string name, Seq<Guid> members)
        => from index in IO.lift(() => Conversions.Present(doc.Groups.Add(name, members)).ToFin(Fault.Of(RhinoReason.Taken, name)))
           from added in Find(doc, new ComponentRef<Group>.ByIndex(index))
           let missing = toSeq(members.Except(Members(doc.Groups, added))).Strict()
           from joined in IO.lift(Fault.Unless(missing.IsEmpty, RhinoReason.Declined, (name, missing)))
           select added;

    private static Option<IO<Group>> Change(RhinoDoc doc, Group group, string name, Seq<Guid> members) {
        ComponentRef<Group> address = new ComponentRef<Group>.ById(group.Id);
        bool rename = !string.Equals(group.Name, name, StringComparison.Ordinal);
        HashSet<Guid> wanted = toHashSet(members);
        HashSet<Guid> current = toHashSet(Members(doc.Groups, group));
        Seq<Guid> missing = members.Filter(id => !current.Contains(id)).Strict();
        Seq<Guid> extras = toSeq(current - wanted);
        return Conversions.Present(rename || !missing.IsEmpty || !extras.IsEmpty,
            from live in Find(doc, address)
            from renamed in when(rename, Products.Accepted(() => doc.Groups.ChangeGroupName(live.Index, name))).As()
            from added in IO.lift(() => Products.Each(missing, (id, index) => Fault.Unless(doc.Groups.AddToGroup(live.Index, id), RhinoReason.Declined, id, index)))
            from dropped in when(!extras.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(extras),
                _ => [Step.Write<ObjectAttributes>(attributes => IO.lift(() => attributes.RemoveFromGroup(live.Index)))], Some(ObjectModes.Ignored)).Map(unit)).As()
            select live);
    }

    // --- [PLANS]

    public static IO<Seq<RowPlan<Group, GroupSpec>>> Plan(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => Planned(doc, groups, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict());

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => Planned(doc, groups, prune).Bind(static edits => edits.MapM(static edit => edit.Write)).Map(RowChanges.All).OnMainThread;

    private static IO<Seq<(RowPlan<Group, GroupSpec> Step, IO<RowChanges> Write)>> Planned(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune)
        => (from plan in IO.lift(() => Fault.Unless(prune != Some(Prune.Purge), RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(Group))).Bind(_ =>
                RowPlan.Of(Conversions.Rows(doc.Groups).Filter(static row => !row.IsDeleted && !row.IsReference), groups,
                    static row => row.Name, static spec => spec.Name, ComponentRef<Group>.Names, prune)))
            from edits in plan.MapM(step => step switch {
                RowPlan<Group, GroupSpec>.Create create => create.Spec.Resolve(doc).Map(ids => Some((Step: step,
                    Write: Added(doc, create.Spec.Name, ids).Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] })))),
                RowPlan<Group, GroupSpec>.Change change => change.Spec.Resolve(doc).Map(ids => Change(doc, change.Row, change.Spec.Name, ids)
                    .Map(write => (Step: step, Write: write.Map(static row => new RowChanges { Changed = [ComponentIdentity.Of(row)] })))),
                RowPlan<Group, GroupSpec>.Remove remove => IO.pure(Some((Step: step,
                    Write: Remove(doc, new ComponentRef<Group>.ById(remove.Row.Id)).Map(static id => new RowChanges { Removed = [id] })))),
                RowPlan<Group, GroupSpec>.Order => IO.fail<Option<(RowPlan<Group, GroupSpec> Step, IO<RowChanges> Write)>>(Fault.Of(RhinoReason.Unsupported, step)),
            })
            select edits.Somes().Strict()).OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PageViewGroups : Table<PageViewGroup> {

    // --- [ROWS]

    private PageViewGroups() { }

    public static PageViewGroups Table { get; } = new();

    protected override RhinoDocCommonTable<PageViewGroup> Host(RhinoDoc doc) => doc.PageViewGroups;

    protected override PageViewGroup Fresh() => new();

    protected override PageViewGroup Copy(PageViewGroup live) {
        PageViewGroup staged = new();
        staged.CopyAttributesFrom(live);
        return staged;
    }

    protected override string FreeName(RhinoDoc doc) => doc.PageViewGroups.GetUnusedName();

    protected override int Insert(RhinoDoc doc, PageViewGroup row) => doc.PageViewGroups.Add(row);

    protected override bool Write(RhinoDoc doc, PageViewGroup row, int index) => doc.PageViewGroups.Modify(row, index, quiet: true);

    protected override bool Delete(RhinoDoc doc, PageViewGroup row) => doc.PageViewGroups.Delete(row.Index, quiet: true);

    // --- [MEMBERS]

    public static IO<Seq<RhinoPageView>> Members(RhinoDoc doc, ComponentRef<PageViewGroup> address)
        => Table.Find(doc, address).Map(static group => Conversions.Rows(group.GetMembers())).OnMainThread;

    public static IO<Unit> Assign(RhinoDoc doc, ComponentRef<PageViewGroup> address, Seq<RhinoPageView> pages)
        => (from owner in Table.Find(doc, address)
            from unique in IO.lift(() => Conversions.Unique(pages, static page => page.RuntimeSerialNumber))
            from local in IO.lift(Products.Each(unique, (page, index) =>
                Fault.Unless(page.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, page.RuntimeSerialNumber, index)))
            let wanted = toHashSet(unique.Map(static page => page.RuntimeSerialNumber))
            let index = owner.Index
            from removed in IO.lift(() => Products.Each(Conversions.Rows(owner.GetMembers()).Filter(page => !wanted.Contains(page.RuntimeSerialNumber)), (page, at) => {
                page.RemoveFromPageViewGroup(index);
                return Fault.Unless(!page.IsInPageViewGroup(index), RhinoReason.Declined, page.RuntimeSerialNumber, at);
            }))
            from ordered in unique.Map(static (page, position) => (Page: page, Position: position)).MapM(((RhinoPageView Page, int Position) item) =>
                from added in unless(item.Page.IsInPageViewGroup(index), IO.lift(void () => item.Page.AddToPageViewGroup(index))).As()
                from sorted in IO.lift(Fin<Unit> () => {
                    item.Page.SetPageViewGroupSortIndex(index, item.Position);
                    return Fault.Unless(item.Page.IsInPageViewGroup(index) && item.Page.PageViewGroupSortIndex(index) == item.Position,
                        RhinoReason.Declined, item.Page.RuntimeSerialNumber, item.Position);
                })
                select sorted)
            select unit).OnMainThread;
}

public sealed class Markups : Table<Markup> {
    private Markups() { }

    public static Markups Table { get; } = new();

    protected override RhinoDocCommonTable<Markup> Host(RhinoDoc doc) => doc.Markups;

    protected override Markup Fresh() => new();

    protected override Markup Copy(Markup live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.Markups.GetUnusedMarkupName();

    protected override int Insert(RhinoDoc doc, Markup row) => doc.Markups.Add(row);

    protected override Option<Func<RhinoDoc, Markup, int>> Reference => Some<Func<RhinoDoc, Markup, int>>(static (doc, row) => doc.Markups.AddReferenceMarkup(row));

    protected override bool Write(RhinoDoc doc, Markup row, int index) => doc.Markups.Modify(row, index, quiet: true);

    protected override bool Delete(RhinoDoc doc, Markup row) => doc.Markups.Delete(row.Index, quiet: true);
}
