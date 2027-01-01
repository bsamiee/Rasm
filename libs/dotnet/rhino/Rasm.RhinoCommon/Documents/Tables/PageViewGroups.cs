using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PageViewGroups : Table<PageViewGroup> {
    public static PageViewGroups Table { get; } = new();

    private PageViewGroups() : base(new(
        static doc => doc.PageViewGroups, Copying(static (row, source) => row.CopyAttributesFrom(source)), static doc => doc.PageViewGroups.GetUnusedName(),
        static (doc, row) => doc.PageViewGroups.Add(row), static (doc, row, index) => doc.PageViewGroups.Modify(row, index, quiet: true),
        Restore: Some(static (RhinoDoc doc, int index) => doc.PageViewGroups.Undelete(index)))) { }

    // --- [ROWS]

    protected override Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort
        => Conversions.Present(OperatingSystem.IsMacOS() || OperatingSystem.IsWindows(), Reordered);

    protected internal override Seq<PageViewGroup> Live(RhinoDoc doc)
        => toSeq(doc.PageViewGroups.GetSorted()).Choose(index => Optional(doc.PageViewGroups.FindIndex(index)))
            .Filter(static row => !row.IsDeleted && !row.IsSystemComponent).Strict();

    protected internal override bool Stays(RhinoDoc doc, PageViewGroup row) => row.MemberCount is not 0;

    private static Fin<Unit> Reordered(RhinoDoc doc, Seq<int> indices) {
        Seq<int> current = Order();
        HashSet<int> live = toHashSet(current);
        Seq<int> wanted = indices + toSeq(current.Except(indices)).Strict();
        return Calls.Each(indices, (index, at) => Fault.Unless(live.Contains(index), RhinoReason.Missing, index, at))
            .Bind(_ => wanted == current ? unit : Update(wanted).BindFail(error => Update(current).Match<Fin<Unit>>(
                Succ: _ => error, Fail: failed => Error.Many(error, failed))));

        Seq<int> Order() => Table.Live(doc).Map(static row => row.Index).Strict();

        Fin<Unit> Update(Seq<int> requested) {
            using SimpleArrayInt order = new(requested);
            UnsafeNativeMethods.CRhinoPageViewGroupTable_UpdateSortIndices(doc.RuntimeSerialNumber, order.ConstPointer(), doc.UndoRecordingIsActive);
            return Fault.Unless(Order() == requested, RhinoReason.Declined, requested);
        }
    }

    // --- [PAGES]

    public static IO<Seq<RhinoPageView>> Members(RhinoDoc doc, ComponentRef<PageViewGroup> address)
        => Table.Find(doc, address).Map(static group => Conversions.Rows(group.GetMembers())).OnMainThread;

    public static IO<Unit> Assign(RhinoDoc doc, ComponentRef<PageViewGroup> address, Seq<RhinoPageView> pages) {
        return Commits.Write(doc,
            from owner in Table.Find(doc, address)
            from unique in IO.lift(() => Conversions.Unique(pages, static page => page.RuntimeSerialNumber))
            from local in IO.lift(Calls.Each(unique, (page, index) =>
                Fault.Unless(page.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, page.RuntimeSerialNumber, index)))
            let index = owner.Index
            let prior = toSeq(Conversions.Rows(owner.GetMembers()).OrderBy(page => page.PageViewGroupSortIndex(index))).Strict()
            from held in EditTransaction.Recorded(unitIO, _ => Assigned(index, prior))
            from assigned in Assigned(index, unique)
            select assigned);

        IO<Unit> Assigned(int index, Seq<RhinoPageView> wanted)
            => from owner in Table.Find(doc, index)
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
}
