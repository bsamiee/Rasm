using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation.Styles;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StyleSetsTests {
    // --- [DEPENDENCIES]

    [Fact]
    public async Task AStyleCyclePreventsPendingWritesToTheOtherTables() {
        StyleSpec spec = new() {
            Linetypes = [new RowSpec<Linetype>("Centerline", [Step.Of<Linetype>(static line => line.SetSegments([2d, -1d]))])],
            DimensionStyles = [
                new DimensionStyleSpec("East", []) { Source = Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ByName("West")) },
                new DimensionStyleSpec("West", []) { Source = Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ByName("East")) },
            ],
        };

        (Fin<RowChanges> result, int added) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from before in IO.lift(() => doc.Linetypes.Count)
            from changed in StyleSets.Reconcile(doc, spec).Try().Run().As()
            select (changed, doc.Linetypes.Count - before)));

        Expect.FailedReason(result, RhinoReason.Repeated);
        Assert.Equal(0, added);
    }

    [Fact]
    public async Task StaleSectionStyleIsRemovedBeforeItsHatchAndBoundaryLinetype() {
        (Seq<ComponentIdentity> removed, Guid hatchId, Guid lineId, Guid sectionId, bool remains, (bool Valid, string Log) audit) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from hatch in HatchPatterns.Table.Put(doc, Some<ComponentRef<HatchPattern>>(new ComponentRef<HatchPattern>.ByName("Obsolete fill")), [
                    Step.Set<HatchPattern, HatchPatternFillType>(static row => row.FillType, static (row, fill) => row.FillType = fill, HatchPatternFillType.Solid),
                ])
                from line in Linetypes.Table.Put(doc, Some<ComponentRef<Linetype>>(new ComponentRef<Linetype>.ByName("Obsolete boundary")), [
                    Step.Write<Linetype>(static row => Calls.Accepted(() => row.SetSegments([3d, -1d]))),
                ])
                from section in SectionStyles.Table.Put(doc, Some<ComponentRef<SectionStyle>>(new ComponentRef<SectionStyle>.ByName("Obsolete section")), [
                    SectionStyles.SetHatch(doc, new ComponentRef<HatchPattern>.ById(hatch.Id)),
                    SectionStyles.SetBoundary(doc, new LinetypeRef.Row(new ComponentRef<Linetype>.ById(line.Id))),
                ])
                let hatchId = hatch.Id
                let lineId = line.Id
                let sectionId = section.Id
                from pruned in Commits.Commit(doc, "Prune dependent styles", StyleSets.Reconcile(doc, new StyleSpec { Prune = Prune.Delete }), Some<Redraw>(new Redraw.Silent()))
                select (
                    pruned.Value.Removed, hatchId, lineId, sectionId,
                    doc.HatchPatterns.Any(row => row.Id == hatchId && !row.IsDeleted)
                        || doc.Linetypes.Any(row => row.Id == lineId && !row.IsDeleted)
                        || doc.SectionStyles.Any(row => row.Id == sectionId && !row.IsDeleted),
                    RhinoHost.Audit(doc))));

        Assert.False(remains);
        Seq<Guid> relevant = removed.Map(static row => row.Id).Filter(id => id == hatchId || id == lineId || id == sectionId).Strict();
        Assert.Equal(toHashSet(Seq(hatchId, lineId, sectionId)), toHashSet(relevant));
        Assert.Equal(sectionId, relevant[0]);
        Assert.True(audit.Valid, audit.Log);
    }
}
