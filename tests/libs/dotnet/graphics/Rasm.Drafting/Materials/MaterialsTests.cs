using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialsTests {
    private static StyleMetrics Style(int model) => new(SheetSize.A2, DrawingScale.FromTerms(1, model).ThrowIfFail());

    private static Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Rectangle(double width, double height)
        => new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, UnitsNet.Length.FromMeters(width), UnitsNet.Length.FromMeters(height)).Outline;

    [Fact]
    public void AnUnhatchedCutTakesTheExtraWideOutlineAndAThinOneIsBlackened() {
        DrawingMarks bare = SectionMaterial.NcsBoardInsulation.Cut(Rectangle(1d, 1d), Style(100));
        DrawingMarks hatched = SectionMaterial.DinBrick.Cut(Rectangle(1d, 1d), Style(100));
        DrawingMarks thin = SectionMaterial.DinBrick.Cut(Rectangle(3d, 0.012d), Style(100));

        Assert.Equal((0, LineWidth.Width100), (bare.Fills.Count, bare.Strokes[0].Style.Width));
        Assert.Equal((1, LineWidth.Width050), (hatched.Fills.Count, hatched.Strokes[0].Style.Width));
        Assert.Equal(HatchFill.Tinted.Solid, Assert.Single(thin.Fills).Fill);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.7m), SectionMaterial.DinBrick.Poche(Style(100), UnitsNet.Length.FromMillimeters(12)).Clearance);
    }

    [Fact]
    public void AnExistingTreeIsAThinCrownRoundItsTrunkAndAProposedOneAThickCrownRoundAThinCross() {
        DrawingMarks Tree(PlantStatus status) => PlantSymbol.Iso11091.Marks(UnitsNet.Length.FromMeters(6), status, Style(50), UnitsNet.Length.FromMeters(0.4m)).ThrowIfFail();
        (DrawingMarks existing, DrawingMarks proposed) = (Tree(PlantStatus.Existing), Tree(PlantStatus.Proposed));

        Assert.Equal([(LineWidth.Width025, UnitsNet.Length.FromMillimeters(60)), (LineWidth.Width050, UnitsNet.Length.FromMillimeters(4))],
            existing.Strokes.Map(static stroke => (stroke.Style.Width, stroke.Points[0].X)));
        Assert.Equal([LineWidth.Width050, LineWidth.Width025, LineWidth.Width025], proposed.Strokes.Map(static stroke => stroke.Style.Width));
        Assert.All(proposed.Strokes[1].Points, static at => Assert.Equal(UnitsNet.Length.Zero, at.Y));
        Assert.All(proposed.Strokes[2].Points, static at => Assert.Equal(UnitsNet.Length.Zero, at.X));
    }
}
