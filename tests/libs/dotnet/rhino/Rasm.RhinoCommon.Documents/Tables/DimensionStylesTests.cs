using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DimensionStylesTests {
    [Fact]
    public async Task AStandardOfInheritingStylesFollowsItsSourceAndPlansNothingOnceApplied()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            Seq<RowSpec<DimensionStyle>> Standard(double gap)
                => toSeq(Range(1, 60)).Map(scale => scale is 1
                    ? new RowSpec<DimensionStyle>("Office 1:1", [
                        Step.Set(static (DimensionStyle row) => row.Font, new Font("Absent Grotesk")),
                        Step.Set(static (DimensionStyle row) => row.TextGap, gap),
                    ])
                    : new RowSpec<DimensionStyle>($"Office 1:{scale}", [Step.Set(static (DimensionStyle row) => row.TextHeight, 2.5d * scale)]) {
                        Source = Some<ComponentRef<DimensionStyle>>("Office 1:1"),
                    }).Rev().Strict();

            return from first in DimensionStyles.Table.Reconcile(doc, Standard(gap: 1d))
                   from repeated in DimensionStyles.Table.Plan(doc, Standard(gap: 1d))
                   from revised in DimensionStyles.Table.Reconcile(doc, Standard(gap: 2d))
                   from settled in DimensionStyles.Table.Plan(doc, Standard(gap: 2d))
                   from observed in IO.lift(() => {
                       Assert.Equal((60, 60), (first.Created.Count, revised.Changed.Count));
                       Assert.Empty(repeated);
                       Assert.Empty(settled);
                       DimensionStyle inherited = doc.DimStyles.FindName("Office 1:50");
                       Assert.Equal((125d, 2d, doc.DimStyles.FindName("Office 1:1").Font.FamilyName), (inherited.TextHeight, inherited.TextGap, inherited.Font.FamilyName));
                   })
                   select unit;
        }));

    [Fact]
    public async Task AHeightOverrideInheritsTheParentGapAndLeavesTheParentStyleIntact() {
        (Guid requested, Guid used, double height, double gap, double parentHeight, double parentGap, bool overrides) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from parent in DimensionStyles.Table.Put(doc, "Label style", [
                    Step.Set(static (DimensionStyle row) => row.TextHeight, 3d),
                    Step.Set(static (DimensionStyle row) => row.TextGap, 1.25d),
                ])
                from text in use(Annotations.Create(doc, static style => TextEntity.Create("Label", Plane.WorldXY, style, wrapped: false, 0d, 0d),
                    Some<ComponentRef<DimensionStyle>>(parent.Id), [
                        Step.Set(static (DimensionStyle row) => row.TextHeight, 7.5d),
                    ]))
                let stored = doc.DimStyles.Find(parent.Id, ignoreDeleted: false)
                from effective in use(() => text.GetDimensionStyle(stored))
                select (parent.Id, text.DimensionStyleId, effective.TextHeight, effective.TextGap, stored.TextHeight, stored.TextGap, text.HasPropertyOverrides)));

        Assert.Equal(requested, used);
        Assert.Equal((7.5d, 1.25d, 3d, 1.25d, true), (height, gap, parentHeight, parentGap, overrides));
    }
}
