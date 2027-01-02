using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialsTests {
    [Fact]
    public void CrosshatchingKeepsTheSpecifiedPenAndRejectsIncompatibleScalesOrPens() {
        UnitsNet.Length spacing = UnitsNet.Length.FromMillimeters(5);
        HatchFill.Lined bare = HatchFill.Lined.Parallel(Angle.Zero, spacing).ThrowIfFail();
        HatchFill.Lined ruled = HatchFill.Lined.Validated(bare.Families, spacing, pen: LineWidth.Width025).ThrowIfFail();
        HatchFill.Lined wide = HatchFill.Lined.Validated(bare.Families, spacing, pen: LineWidth.Width035).ThrowIfFail();
        HatchFill.Lined model = HatchFill.Lined.Parallel(Angle.Zero, spacing, trueSize: true).ThrowIfFail();

        Assert.Equal(ruled.Pen, bare.Combine(ruled).ThrowIfFail().Pen);
        Assert.Equal(ruled.Pen, ruled.Combine(bare).ThrowIfFail().Pen);
        _ = Expect.FailedReason(ruled.Combine(wide), DraftingReason.Incompatible);
        _ = Expect.FailedReason(model.Combine(bare), DraftingReason.Incompatible);
    }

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
    public void AnOpeningInACutWallKeepsItsOutlineAndNoneOfTheFill() {
        SheetBounds opening = new(UnitsNet.Length.FromMeters(1), UnitsNet.Length.FromMeters(1), UnitsNet.Length.FromMeters(3), UnitsNet.Length.FromMeters(3));
        DrawingMarks wall = SectionMaterial.DinBrick.Cut(Rectangle(4d, 4d), Style(100), opening.Outline);
        SheetBounds within = new SheetBounds(UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(30), UnitsNet.Length.FromMillimeters(30))
            .Inset(UnitsNet.Length.FromMicrometers(1));

        Assert.Equal((2, 1), (wall.Strokes.Count, wall.Fills.Count));
        Assert.All(wall.Ruled().Strokes.Skip(2), line => Assert.False(within.Contains((line.Points[0].X + line.Points[^1].X) / 2, (line.Points[0].Y + line.Points[^1].Y) / 2)));
    }

    [Fact]
    public void AnExistingTreeIsAThinCrownRoundItsTrunkAndAProposedOneAThickCrownRoundAThinCross() {
        static DrawingMarks Tree(PlantStatus status) => PlantSymbol.Iso11091.Marks(UnitsNet.Length.FromMeters(6), status, Style(50), UnitsNet.Length.FromMeters(0.4m)).ThrowIfFail();
        (DrawingMarks existing, DrawingMarks proposed) = (Tree(PlantStatus.Existing), Tree(PlantStatus.Proposed));

        Assert.Equal([(LineWidth.Width025, UnitsNet.Length.FromMillimeters(60)), (LineWidth.Width050, UnitsNet.Length.FromMillimeters(4))],
            existing.Strokes.Map(static stroke => (stroke.Style.Width, stroke.Points[0].X)));
        Assert.Equal([LineWidth.Width050, LineWidth.Width025, LineWidth.Width025], proposed.Strokes.Map(static stroke => stroke.Style.Width));
        Assert.All(proposed.Strokes[1].Points, static at => Assert.Equal(UnitsNet.Length.Zero, at.Y));
        Assert.All(proposed.Strokes[2].Points, static at => Assert.Equal(UnitsNet.Length.Zero, at.X));
    }

    private static StyleMetrics Style(int model) => new(SheetSize.A2, DrawingScale.FromTerms(1, model).ThrowIfFail());

    private static Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Rectangle(double width, double height)
        => new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, UnitsNet.Length.FromMeters(width), UnitsNet.Length.FromMeters(height)).Outline;
}
