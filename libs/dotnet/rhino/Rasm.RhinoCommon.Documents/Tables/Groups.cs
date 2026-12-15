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

public sealed record GroupSpec(string Name, ObjectTarget Members);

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

    public static IO<Group> Find(RhinoDoc doc, ComponentRef<Group> address) => address.Find(doc.Groups).OnMainThread;

    public static IO<Seq<Guid>> Members(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Map(group => Conversions.Rows(doc.Groups.GroupMembers(group.Index)).Map(static found => found.Id).Strict()).OnMainThread;

    public static IO<int> Act(RhinoDoc doc, ComponentRef<Group> address, GroupAct act) => Find(doc, address).Bind(group => IO.lift(() => act.Run(doc.Groups, group.Index))).OnMainThread;

    public static IO<int> PurgeUnused(RhinoDoc doc) => IO.lift(() => doc.Groups.PurgeUnused()).OnMainThread;

    // --- [WRITES]

    public static IO<Group> Put(RhinoDoc doc, Option<ComponentRef<Group>> address, GroupSpec spec)
        => spec.Members.In(doc).Map(static found => found.Map(static held => held.Id).Distinct().Strict())
            .Bind(members => address.Match(
                Some: held => held switch {
                    ComponentRef<Group>.ByName => (Changed(doc, held, spec.Name, members) | @catch(
                            static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing),
                            _ => Added(doc, spec.Name, members)))
                        .As(),
                    ComponentRef<Group>.ById or ComponentRef<Group>.ByIndex => Changed(doc, held, spec.Name, members),
                },
                None: () => Added(doc, spec.Name, members)))
            .OnMainThread;

    public static IO<ComponentIdentity> Remove(RhinoDoc doc, ComponentRef<Group> address)
        => Find(doc, address).Map(static group => (Group: group, Identity: ComponentIdentity.Of(group)))
            .Bind(held => Products.Accepted(() => doc.Groups.Delete(held.Group.Index)).Map(_ => held.Identity))
            .OnMainThread;

    private static IO<Group> Added(RhinoDoc doc, string name, Seq<Guid> members)
        => IO.lift(() => Conversions.Present(doc.Groups.Add(name, members)).ToFin(Fault.Of(RhinoReason.Taken, name))).Bind(index => Find(doc, new ComponentRef<Group>.ByIndex(index)));

    private static IO<Group> Changed(RhinoDoc doc, ComponentRef<Group> address, string name, Seq<Guid> members)
        => from group in Find(doc, address)
           from renamed in when(!string.Equals(group.Name, name, StringComparison.Ordinal), Products.Accepted(() => doc.Groups.ChangeGroupName(group.Index, name))).As()
           from held in IO.lift(() => toHashSet(Conversions.Rows(doc.Groups.GroupMembers(group.Index)).Map(static found => found.Id)))
           let missing = toSeq(toHashSet(members) - held)
           let extras = toSeq(held - toHashSet(members))
           from added in when(!missing.IsEmpty, Products.Accepted(() => doc.Groups.AddToGroup(group.Index, missing))).As()
           from dropped in when(!extras.IsEmpty, ObjectEdits.Attributes(
                   doc,
                   new ObjectTarget.Ids(extras),
                   _ => [Step.Set<ObjectAttributes, bool>(attributes => attributes.IsInGroup(group.Index), (attributes, _) => attributes.RemoveFromGroup(group.Index), false)],
                   Some(ObjectModes.Ignored))
               .Map(static _ => unit)).As()
           from read in Find(doc, new ComponentRef<Group>.ById(group.Id))
           select read;

    // --- [PLANS]

    public static IO<Seq<RowPlan<Group, GroupSpec>>> Plan(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => IO.lift(() =>
                from purged in Fault.Unless(!prune.Exists(static held => held == Prune.Purge), RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(Group)))
                from planned in RowPlan.Of(
                    Conversions.Rows(doc.Groups).Filter(static group => !group.IsDeleted).Strict(), groups, static group => group.Name, static spec => spec.Name, ComponentRef<Group>.Names, prune)
                select planned)
            .Bind(planned => planned.MapM(step => step switch {
        RowPlan<Group, GroupSpec>.Change { Row: var row, Spec: var spec } => spec.Members.In(doc).Map(found =>
            Conversions.Present(
                !string.Equals(row.Name, spec.Name, StringComparison.Ordinal)
                || toHashSet(found.Map(static held => held.Id)) != toHashSet(Conversions.Rows(doc.Groups.GroupMembers(row.Index)).Map(static held => held.Id)),
                step)),
                RowPlan<Group, GroupSpec>.Create or RowPlan<Group, GroupSpec>.Remove or RowPlan<Group, GroupSpec>.Order => IO.pure(Some(step)),
            }))
            .Map(static steps => steps.Somes().Strict())
            .OnMainThread;

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<GroupSpec> groups, Option<Prune> prune = default)
        => Plan(doc, groups, prune).Bind(plan => plan.MapM(step => step switch {
            RowPlan<Group, GroupSpec>.Create { Spec: var spec } => Put(doc, None, spec).Map(static group => new RowChanges { Created = [ComponentIdentity.Of(group)] }),
            RowPlan<Group, GroupSpec>.Change { Row: var row, Spec: var spec } => Put(doc, Some<ComponentRef<Group>>(new ComponentRef<Group>.ById(row.Id)), spec)
                .Map(static group => new RowChanges { Changed = [ComponentIdentity.Of(group)] }),
            RowPlan<Group, GroupSpec>.Remove { Row: var row } => Remove(doc, new ComponentRef<Group>.ById(row.Id)).Map(static removed => new RowChanges { Removed = [removed] }),
            RowPlan<Group, GroupSpec>.Order => IO.pure(new RowChanges()),
        }))
            .Map(RowChanges.All);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PageViewGroups : Table<PageViewGroup> {

    // --- [ROWS]

    private PageViewGroups() { }

    public static PageViewGroups Table { get; } = new();

    protected override RhinoDocCommonTable<PageViewGroup> Host(RhinoDoc doc) => doc.PageViewGroups;

    protected override PageViewGroup Fresh() => new();

    protected override PageViewGroup Copy(PageViewGroup live) => map(new PageViewGroup(), staged => fun(() => staged.CopyAttributesFrom(live))().Return(staged));

    protected override string FreeName(RhinoDoc doc) => doc.PageViewGroups.GetUnusedName();

    protected override int Insert(RhinoDoc doc, PageViewGroup row) => doc.PageViewGroups.Add(row);

    protected override bool Write(RhinoDoc doc, PageViewGroup row, int index) => doc.PageViewGroups.Modify(row, index, quiet: true);

    protected override bool Delete(RhinoDoc doc, PageViewGroup row) => doc.PageViewGroups.Delete(row.Index, quiet: true);

    // --- [MEMBERS]

    public static IO<Seq<RhinoPageView>> Members(RhinoDoc doc, ComponentRef<PageViewGroup> address)
        => Table.Find(doc, address).Map(static group => Conversions.Rows(group.GetMembers())).OnMainThread;

    public static IO<Unit> Assign(RhinoDoc doc, ComponentRef<PageViewGroup> address, Seq<RhinoPageView> pages)
        => (from group in Table.Find(doc, address)
            from held in IO.lift(() => Conversions.Rows(group.GetMembers()))
            from removed in held.Filter(page => !pages.Exists(kept => kept.RuntimeSerialNumber == page.RuntimeSerialNumber))
                .MapM(page => IO.lift(() => page.RemoveFromPageViewGroup(group.Index)))
            from added in pages.Filter(page => !held.Exists(kept => kept.RuntimeSerialNumber == page.RuntimeSerialNumber))
                .MapM(page => IO.lift(() => page.AddToPageViewGroup(group.Index)))
            from ordered in pages.Map(static (page, position) => (Page: page, Position: position))
                .MapM(row => IO.lift(() => row.Page.SetPageViewGroupSortIndex(group.Index, row.Position)))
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
