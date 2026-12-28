using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StyleSetsTests {
    [Fact]
    public async Task AStyleCyclePreventsPendingWritesToTheOtherTables() {
        StyleSpec spec = new() {
            Linetypes = [new RowSpec<Linetype>("Centerline", [Step.Of<Linetype>(static line => line.SetSegments([2d, -1d]))])],
            DimensionStyles = [
                new RowSpec<DimensionStyle>("East", []) { Source = Some<ComponentRef<DimensionStyle>>("West") },
                new RowSpec<DimensionStyle>("West", []) { Source = Some<ComponentRef<DimensionStyle>>("East") },
            ],
        };

        (Fin<RowChanges> result, int before, int after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Linetypes.Count)
            from changed in StyleSets.Reconcile(doc, spec).Try().Run().As()
            select (changed, before, doc.Linetypes.Count)));

        Expect.FailedReason(result, RhinoReason.Repeated);
        Assert.Equal(before, after);
    }

    [Fact]
    public async Task StaleSectionStyleIsRemovedBeforeItsHatchAndBoundaryLinetype() {
        (Seq<Guid> removed, Guid hatch, Guid line, Guid section, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from hatch in HatchPatterns.Table.Put(doc, "Obsolete fill", [Step.Set(static (HatchPattern row) => row.FillType, HatchPatternFillType.Solid)])
            from line in Linetypes.Table.Put(doc, "Obsolete boundary", [Step.Of<Linetype>(static row => row.SetSegments([3d, -1d]))])
            from section in SectionStyles.Table.Put(doc, "Obsolete section", [
                SectionStyles.SetHatch(doc, hatch.Id),
                SectionStyles.SetBoundary(doc, new ComponentRef<Linetype>(line.Id)),
            ])
            let ids = (Hatch: hatch.Id, Line: line.Id, Section: section.Id)
            from pruned in StyleSets.Reconcile(doc, new StyleSpec { Prune = Prune.Delete })
            select (pruned.Removed.Map(static row => row.Id).Strict(), ids.Hatch, ids.Line, ids.Section, RhinoHost.Audit(doc))));

        Seq<Guid> stale = removed.Filter(id => id == hatch || id == line || id == section).Strict();
        Assert.Equal((3, section), (stale.Count, stale[0]));
        Assert.True(audit.Valid, audit.Log);
    }
}
