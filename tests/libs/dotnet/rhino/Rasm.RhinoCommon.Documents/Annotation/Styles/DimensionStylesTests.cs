using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation.Styles;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DimensionStylesTests {
    [Fact]
    public async Task AHeightOverrideInheritsTheParentGapAndLeavesTheParentStyleIntact() {
        (Guid requested, Guid used, double height, double gap, double parentHeight, double parentGap, bool overrides) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from parent in DimensionStyles.Table.Put(doc, Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ByName("Label style")), [
                    Step.Set<DimensionStyle, double>(static row => row.TextHeight, static (row, height) => row.TextHeight = height, 3d),
                    Step.Set<DimensionStyle, double>(static row => row.TextGap, static (row, gap) => row.TextGap = gap, 1.25d),
                ])
                from text in use(Annotations.Create(doc, static style => TextEntity.Create("Label", Plane.WorldXY, style, wrapped: false, 0d, 0d),
                    Some<ComponentRef<DimensionStyle>>(new ComponentRef<DimensionStyle>.ById(parent.Id)), [
                        Step.Set<DimensionStyle, double>(static row => row.TextHeight, static (row, height) => row.TextHeight = height, 7.5d),
                    ]))
                let stored = doc.DimStyles.Find(parent.Id, ignoreDeleted: false)
                from effective in use(() => text.GetDimensionStyle(stored))
                select (parent.Id, text.DimensionStyleId, effective.TextHeight, effective.TextGap, stored.TextHeight, stored.TextGap, text.HasPropertyOverrides)));

        Assert.Equal(requested, used);
        Assert.Equal((7.5d, 1.25d, 3d, 1.25d, true), (height, gap, parentHeight, parentGap, overrides));
    }
}
