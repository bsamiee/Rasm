using CsCheck;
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

    // --- [FILLS]

    [Fact]
    public void ATiledLineRepeatsAtEveryTileAndNowhereBetween()
        => Gen.Int[0, 6].Select(Gen.Int[0, 6], Gen.Int[-6, 6], Gen.Int[-6, 6]).Where(static (_, _, across, up) => across != 0 || up != 0).Sample(static (x, y, across, up) => {
            (UnitsNet.Length Width, UnitsNet.Length Height) tile = (UnitsNet.Length.FromMillimeters(7), UnitsNet.Length.FromMillimeters(5));
            LineFamily family = Assert.Single(HatchFill.Lined.Repeating(tile, UnitsNet.Length.FromMillimeters(1), [(
                (UnitsNet.Length.FromMillimeters(x), UnitsNet.Length.FromMillimeters(y)),
                (UnitsNet.Length.FromMillimeters(x + across), UnitsNet.Length.FromMillimeters(y + up)))]).ThrowIfFail().Families);
            (double sine, double cosine) = double.SinCos(family.Angle.Radians.ToDouble());
            double period = family.Dashes.Sum(static dash => double.Abs(dash.Millimeters.ToDouble()));

            Assert.True(period is 0d || double.Abs(period * family.Step.Across.Millimeters.ToDouble() - 7d * 5d) < 1e-9);
            Assert.All(Seq((Columns: 1, Rows: 0), (Columns: 0, Rows: 1)), step => {
                (double right, double above) = (7d * step.Columns, 5d * step.Rows);
                double lines = (above * cosine - right * sine) / family.Step.Across.Millimeters.ToDouble();
                double along = right * cosine + above * sine - double.Round(lines) * family.Step.Along.Millimeters.ToDouble();

                Assert.Equal(double.Round(lines), lines, 1e-9);
                Assert.True(period is 0d || double.Abs(along / period - double.Round(along / period)) < 1e-9);
            });
        });

    [Fact]
    public void APaperHatchKeepsTheLeastGapOfIso128WhateverThePen()
        => Assert.All(SectionMaterial.Din.Bind(static material => toSeq(LineWidth.Series).Map(pen => (Material: material, Pen: pen))), static row =>
            Assert.True(row.Material.At(DrawingScale.Full, row.Pen).Exists(fill => fill is not HatchFill.Lined lined
                || (lined.Pitch >= row.Pen.Width * 2 && lined.Pitch >= UnitsNet.Length.FromMillimeters(0.7m)))));

    [Fact]
    public void AHalfBondStacksItsPerpendsEverySecondCourse() {
        HatchFill.Lined bond = HatchFill.Lined.Coursed(UnitsNet.Length.FromMillimeters(75), UnitsNet.Length.Zero, [
            (UnitsNet.Length.Zero, [UnitsNet.Length.FromMillimeters(225)]), (UnitsNet.Length.FromMillimeters(112.5m), [UnitsNet.Length.FromMillimeters(225)]),
        ]).ThrowIfFail();
        (Seq<LineFamily> beds, Seq<LineFamily> perpends) = bond.Families.Partition(static family => family.Dashes.IsEmpty);

        Assert.All(beds, static bed => Assert.Equal(UnitsNet.Length.FromMillimeters(150), bed.Step.Across));
        Assert.All(perpends, static perpend => Assert.Equal((UnitsNet.Length.Zero, UnitsNet.Length.FromMillimeters(225)), perpend.Step));
        Assert.All(perpends, static perpend => Assert.Equal([UnitsNet.Length.FromMillimeters(75), UnitsNet.Length.FromMillimeters(-75)], perpend.Dashes));
        Assert.Equal((UnitsNet.Length.FromMillimeters(112.5m), UnitsNet.Length.FromMillimeters(75)),
            (perpends[1].Origin.X - perpends[0].Origin.X, perpends[1].Origin.Y - perpends[0].Origin.Y));
    }

    [Fact]
    public void CoursesOfUnequalRunCannotRepeatAsOneBond()
        => _ = Expect.FailedReason(HatchFill.Lined.Coursed(UnitsNet.Length.FromMillimeters(65), UnitsNet.Length.FromMillimeters(10), [
            (UnitsNet.Length.Zero, [UnitsNet.Length.FromMillimeters(215)]), (UnitsNet.Length.Zero, [UnitsNet.Length.FromMillimeters(102.5m)]),
        ]), DraftingReason.Uneven);

    [Fact]
    public void ACoursingFollowsTheScaleAndDropsItsJointFacesBeforeItsCourses() {
        Seq<(UnitsNet.Length Offset, Seq<UnitsNet.Length> Units)> Courses(decimal unit) => [(UnitsNet.Length.Zero, [UnitsNet.Length.FromMillimeters(unit)])];
        SectionMaterial brickwork = SectionMaterial.Validated("Coursed brick", [
            (None, HatchFill.Lined.Coursed(UnitsNet.Length.FromMillimeters(75), UnitsNet.Length.Zero, Courses(225)).ThrowIfFail()),
            (DrawingScale.FromTerms(1, 100).ThrowIfFail(), HatchFill.Lined.Coursed(UnitsNet.Length.FromMillimeters(65), UnitsNet.Length.FromMillimeters(10), Courses(215)).ThrowIfFail()),
        ]).ThrowIfFail();
        Option<UnitsNet.Length> Pitch(int model) => brickwork.At(DrawingScale.FromTerms(1, model).ThrowIfFail(), LineWidth.Width018)
            .Bind(static fill => fill is HatchFill.Lined lined ? Some(lined.Pitch) : None);

        Assert.Equal(Some(UnitsNet.Length.FromMillimeters(1)), Pitch(10));
        Assert.Equal(Some(UnitsNet.Length.FromMillimeters(1.5m)), Pitch(50));
        Assert.True(Pitch(200).IsNone);
    }

    // --- [CUT_AREAS]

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

    // --- [PLANTS]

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
