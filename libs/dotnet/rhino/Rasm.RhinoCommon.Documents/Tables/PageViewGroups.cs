using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PageViewGroups : Table<PageViewGroup> {

    // --- [ROWS]

    private PageViewGroups() { }

    public static PageViewGroups Table { get; } = new();

    protected override RhinoDocCommonTable<PageViewGroup> Host(RhinoDoc doc) => doc.PageViewGroups;

    protected internal override Seq<PageViewGroup> Live(RhinoDoc doc)
        => toSeq(doc.PageViewGroups.GetSorted()).Map(index => doc.PageViewGroups[index]).Filter(static row => !row.IsDeleted).Strict();

    protected override PageViewGroup Fresh() => new();

    protected override PageViewGroup Copy(PageViewGroup live) {
        PageViewGroup staged = new();
        staged.CopyAttributesFrom(live);
        return staged;
    }

    protected override string FreeName(RhinoDoc doc) => doc.PageViewGroups.GetUnusedName();

    protected override int Insert(RhinoDoc doc, PageViewGroup row) => doc.PageViewGroups.Add(row);

    protected override bool Write(RhinoDoc doc, PageViewGroup row, int index) => doc.PageViewGroups.Modify(row, index, quiet: true);

    protected override Option<Func<RhinoDoc, int>> Unused
        => Some<Func<RhinoDoc, int>>(static doc => doc.Purge(PurgeFilter.LayoutGroups).PurgedCount(PurgeFilter.LayoutGroups));

    // --- [MEMBERS]

    public static IO<Seq<RhinoPageView>> Members(RhinoDoc doc, ComponentRef<PageViewGroup> address)
        => Table.Find(doc, address).Map(static group => Conversions.Rows(group.GetMembers())).OnMainThread;

    public static IO<Unit> Assign(RhinoDoc doc, ComponentRef<PageViewGroup> address, Seq<RhinoPageView> pages)
        => Commits.Commit(doc, nameof(Assign),
            from owner in Table.Find(doc, address)
            from unique in IO.lift(() => Conversions.Unique(pages, static page => page.RuntimeSerialNumber))
            from local in IO.lift(Calls.Each(unique, (page, index) =>
                Fault.Unless(page.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, page.RuntimeSerialNumber, index)))
            let wanted = toHashSet(unique.Map(static page => page.RuntimeSerialNumber))
            let index = owner.Index
            from removed in IO.lift(() => Calls.Each(Conversions.Rows(owner.GetMembers()).Filter(page => !wanted.Contains(page.RuntimeSerialNumber)), (page, at) => {
                page.RemoveFromPageViewGroup(index);
                return Fault.Unless(!page.IsInPageViewGroup(index), RhinoReason.Declined, page.RuntimeSerialNumber, at);
            }))
            from ordered in unique.Map(static (page, position) => (Page: page, Position: position)).MapM(item =>
                unless(item.Page.IsInPageViewGroup(index), IO.lift(() => item.Page.AddToPageViewGroup(index))).As()
                    >> IO.lift(() => {
                        item.Page.SetPageViewGroupSortIndex(index, item.Position);
                        return Fault.Unless(item.Page.IsInPageViewGroup(index) && item.Page.PageViewGroupSortIndex(index) == item.Position,
                            RhinoReason.Declined, item.Page.RuntimeSerialNumber, item.Position);
                    }))
            select unit, new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    // --- [ORDER]

    public static IO<Seq<PageViewGroup>> Sorted(RhinoDoc doc) => IO.lift(() => Table.Live(doc)).OnMainThread;

    public static unsafe IO<Unit> Reorder(RhinoDoc doc, Seq<ComponentRef<PageViewGroup>> order)
        => Native.Available
            ? Commits.Commit(doc, nameof(Reorder),
                from groups in order.MapM(address => Table.Find(doc, address))
                from unique in IO.lift(() => Conversions.Unique(groups, static row => row.Id))
                let indices = unique.Map(static row => row.Index).Strict()
                from sorted in IO.lift(() => Grips.Pin<int, Fin<byte>>(indices, ptr => Native.Value<byte>(
                    nameof(Reorder), _ => DocumentNative.rhino_page_view_groups_sort(doc.RuntimeSerialNumber, ptr, (nuint)indices.Count))))
                select unit, new Redraw.Silent()).Map(static _ => unit).OnMainThread
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(Reorder))).OnMainThread;

    // --- [HISTORY]

    public static IO<Unit> Undelete(RhinoDoc doc, ComponentRef<PageViewGroup> address)
        => IO.lift(() => doc.PageViewGroups).Bind(table => address.Find(table, deleted: true))
            .Bind(group => Calls.Accepted(() => doc.PageViewGroups.Undelete(group.Id)))
            .OnMainThread;

    public static IO<Unit> UndoModify(RhinoDoc doc, ComponentRef<PageViewGroup> address, Option<uint> undoRecordSerialNumber = default)
        => Table.Find(doc, address).Bind(group => Calls.Accepted(() => undoRecordSerialNumber.Match(
            Some: serial => doc.PageViewGroups.UndoModify(group.Id, serial),
            None: () => doc.PageViewGroups.UndoModify(group.Id)))).OnMainThread;
}
