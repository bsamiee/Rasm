using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlantsTests {
    [Fact]
    public void AnExistingTreeHasAThinCrownAndAThickTrunkRingOfItsMeasuredDiameter() {
        DrawingMarks marks = PlantSymbol.Iso11091.At(UnitsNet.Length.FromMeters(6), DrawingScale.FromTerms(1, 50).ThrowIfFail(),
            PlantStatus.Existing, LineGroup.Group050, UnitsNet.Length.FromMeters(0.4m)).ThrowIfFail();

        Assert.Equal([(LineWidth.Width025, UnitsNet.Length.FromMeters(3)), (LineWidth.Width050, UnitsNet.Length.FromMeters(0.2m))],
            marks.Strokes.Map(static stroke => (stroke.Style.Width, stroke.Points[0].X)));
        Assert.True(marks.Fills.IsEmpty);
    }

    [Fact]
    public void AProposedTreeHasAThickCrownAndAThinCross() {
        DrawingMarks marks = PlantSymbol.Iso11091.At(UnitsNet.Length.FromMeters(6), DrawingScale.FromTerms(1, 50).ThrowIfFail(), PlantStatus.Proposed, LineGroup.Group050).ThrowIfFail();
        (Seq<(UnitsNet.Length X, UnitsNet.Length Y)> level, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> upright) = (marks.Strokes[1].Points, marks.Strokes[2].Points);

        Assert.Equal([LineWidth.Width050, LineWidth.Width025, LineWidth.Width025], marks.Strokes.Map(static stroke => stroke.Style.Width));
        Assert.All(level, static at => Assert.Equal(UnitsNet.Length.Zero, at.Y));
        Assert.All(upright, static at => Assert.Equal(UnitsNet.Length.Zero, at.X));
    }

    [Fact]
    public void ATrunkTooSmallForARingIsBlackened()
        => Assert.Equal([HatchFill.Tinted.Solid], PlantSymbol.Iso11091.At(UnitsNet.Length.FromMeters(6), DrawingScale.FromTerms(1, 500).ThrowIfFail(),
            PlantStatus.Existing, LineGroup.Group050, UnitsNet.Length.FromMeters(0.4m)).ThrowIfFail().Fills.Map(static fill => fill.Fill));

    [Fact]
    public void ATreeGainsLimbsAndThenATintAsTheScaleGrows() {
        DrawingMarks At(int model) => PlantSymbol.Broadleaf.At(UnitsNet.Length.FromMeters(8), DrawingScale.FromTerms(1, model).ThrowIfFail(), PlantStatus.Proposed, LineGroup.Group050).ThrowIfFail();

        Assert.Equal(3, At(500).Strokes.Count);
        Assert.True(At(200).Strokes.Count > At(500).Strokes.Count);
        Assert.Equal((0, 1), (At(200).Fills.Count, At(100).Fills.Count));
    }
}
