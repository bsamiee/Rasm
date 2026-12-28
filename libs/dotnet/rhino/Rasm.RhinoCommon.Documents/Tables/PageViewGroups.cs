using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PageViewGroups : Table<PageViewGroup> {
    private PageViewGroups() { }

    public static PageViewGroups Table { get; } = new();

    // --- [ROWS]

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

    protected override Option<Func<RhinoDoc, int, bool>> Restore => Some<Func<RhinoDoc, int, bool>>(static (doc, index) => doc.PageViewGroups.Undelete(index));

    protected override Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort
        => Conversions.Present<Func<RhinoDoc, Seq<int>, Fin<Unit>>>(Native.Available, Reordered);

    private static unsafe Fin<Unit> Reordered(RhinoDoc doc, Seq<int> indices)
        => Native.Pinned(indices, order => Native.Value<byte>(
            nameof(Reorder), _ => DocumentNative.rhino_page_view_groups_sort(doc.RuntimeSerialNumber, order, (nuint)indices.Count))).Map(static _ => unit);

    protected override Option<Func<RhinoDoc, int>> Unused
        => Some<Func<RhinoDoc, int>>(static doc => doc.Purge(PurgeFilter.LayoutGroups).PurgedCount(PurgeFilter.LayoutGroups));

    // --- [PAGES]

    public static IO<Seq<RhinoPageView>> Members(RhinoDoc doc, ComponentRef<PageViewGroup> address)
        => Table.Find(doc, address).Map(static group => Conversions.Rows(group.GetMembers())).OnMainThread;

    public static IO<Unit> Assign(RhinoDoc doc, ComponentRef<PageViewGroup> address, Seq<RhinoPageView> pages) {
        return Commits.Commit(doc, nameof(Assign),
            from owner in Table.Find(doc, address)
            from unique in IO.lift(() => Conversions.Unique(pages, static page => page.RuntimeSerialNumber))
            from local in IO.lift(Calls.Each(unique, (page, index) =>
                Fault.Unless(page.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, page.RuntimeSerialNumber, index)))
            let index = owner.Index
            let prior = toSeq(Conversions.Rows(owner.GetMembers()).OrderBy(page => page.PageViewGroupSortIndex(index))).Strict()
            from held in EditTransaction.Recorded(unitIO, _ => Assigned(index, prior))
            from assigned in Assigned(index, unique)
            select assigned, new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

        IO<Unit> Assigned(int index, Seq<RhinoPageView> wanted)
            => from owner in Table.Find(doc, new ComponentRef<PageViewGroup>.ByIndex(index))
               let kept = toHashSet(wanted.Map(static page => page.RuntimeSerialNumber))
               from removed in IO.lift(() => Calls.Each(Conversions.Rows(owner.GetMembers()).Filter(page => !kept.Contains(page.RuntimeSerialNumber)), (page, at) => {
                   page.RemoveFromPageViewGroup(index);
                   return Fault.Unless(!page.IsInPageViewGroup(index), RhinoReason.Declined, page.RuntimeSerialNumber, at);
               }))
               from ordered in IO.lift(() => Calls.Each(wanted, (page, at) => {
                   if (!page.IsInPageViewGroup(index)) page.AddToPageViewGroup(index);
                   page.SetPageViewGroupSortIndex(index, at);
                   return Fault.Unless(page.IsInPageViewGroup(index) && page.PageViewGroupSortIndex(index) == at, RhinoReason.Declined, page.RuntimeSerialNumber, at);
               }))
               select unit;
    }

    // --- [HISTORY]

    public static IO<Unit> UndoModify(RhinoDoc doc, ComponentRef<PageViewGroup> address, Option<uint> undoRecordSerialNumber = default)
        => Table.Find(doc, address).Bind(group => Calls.Accepted(() => undoRecordSerialNumber.Match(
            Some: serial => doc.PageViewGroups.UndoModify(group.Id, serial),
            None: () => doc.PageViewGroups.UndoModify(group.Id)))).OnMainThread;
}
