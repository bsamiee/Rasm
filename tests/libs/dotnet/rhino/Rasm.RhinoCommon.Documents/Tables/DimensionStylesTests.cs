using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DimensionStylesTests {
    [Fact]
    public async Task AHeightOverrideInheritsTheParentGapAndLeavesTheParentStyleIntact() {
        (Guid requested, Guid used, (double Height, double Gap) label, (double Height, double Gap) parent) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from style in DimensionStyles.Table.Put(doc, "Label style", [
                Step.Set(static (DimensionStyle row) => row.TextHeight, 3d), Step.Set(static (DimensionStyle row) => row.TextGap, 1.25d),
            ])
            from text in use(Annotations.Create(doc, static held => TextEntity.Create("Label", Plane.WorldXY, held, wrapped: false, 0d, 0d),
                Some<ComponentRef<DimensionStyle>>(style.Id), [Step.Set(static (DimensionStyle row) => row.TextHeight, 7.5d)]))
            let stored = doc.DimStyles.Find(style.Id, ignoreDeleted: false)
            from effective in use(() => text.GetDimensionStyle(stored))
            select (style.Id, text.DimensionStyleId, (effective.TextHeight, effective.TextGap), (stored.TextHeight, stored.TextGap))));

        Assert.Equal(requested, used);
        Assert.Equal(((7.5d, 1.25d), (3d, 1.25d)), (label, parent));
    }
}
