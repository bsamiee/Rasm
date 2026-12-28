using Rasm.Drafting.Sheets;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinesTests {
    [Fact]
    public void RoundEndsLeaveTwelveWidthsOfInkAndThreeOfDaylightOnHiddenLines()
        => Assert.All(LineWidth.Series, static pen => {
            Seq<UnitsNet.Length> pattern = toSeq(LineRole.Hidden.Type.Pattern(pen, LineCap.Round));

            Assert.Collection(pattern,
                stroke => Assert.Equal(pen.Width * 12, stroke + pen.Width),
                gap => Assert.Equal(pen.Width * 3, -gap - pen.Width));
        });

    [Fact]
    public void APointShorterThanThePenBecomesASingleCapInsteadOfAGap() => Assert.Equal(UnitsNet.Length.Zero, toSeq(LineType.Dotted.Pattern(LineWidth.Width035, LineCap.Round))[0]);

    [Fact]
    public void EachIso128LineGroupPairsItsWideLineWithTheNarrowAndExtraWideWidthsOfTheStandard()
        => Assert.All(Seq<(LineGroup Group, decimal Narrow, decimal Wide, decimal ExtraWide)>(
            (LineGroup.Group025, 0.13m, 0.25m, 0.5m), (LineGroup.Group035, 0.18m, 0.35m, 0.7m), (LineGroup.Group050, 0.25m, 0.5m, 1m),
            (LineGroup.Group070, 0.35m, 0.7m, 1.4m), (LineGroup.Group100, 0.5m, 1m, 2m)), static row =>
            Assert.Equal(
                (UnitsNet.Length.FromMillimeters(row.Narrow), UnitsNet.Length.FromMillimeters(row.Wide), UnitsNet.Length.FromMillimeters(row.ExtraWide)),
                (row.Group.Width(LineWeight.Narrow).Width, row.Group.Width(LineWeight.Wide).Width, row.Group.Width(LineWeight.ExtraWide).Width)));

    [Fact]
    public void LineWidthSteppingAndNearestMatchFollowTheIso128RootTwoProgression() {
        Assert.True(LineWidth.Width025 < LineWidth.Width050);
        Assert.Equal(Some(LineWidth.Width050), LineWidth.Width025.Shift(2));
        Assert.True(LineWidth.Width013.Shift(-1).IsNone);
        Assert.True(LineWidth.Width200.Shift(1).IsNone);
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.7m), LineWidth.Width025.MinimumGap);
        Assert.Equal(UnitsNet.Length.FromMillimeters(1.4m), LineWidth.Width070.MinimumGap);
        Assert.Equal(Some(LineWidth.Width035), LineWidth.Nearest(UnitsNet.Length.FromMillimeters(0.36m)));
        Assert.True(LineWidth.Nearest(UnitsNet.Length.Zero).IsNone);
        Assert.Equal(Some(LineGroup.Group050), LineGroup.Nearest(UnitsNet.Length.FromMillimeters(0.52m)));
    }

    [Fact]
    public void StrokePeriodAndSymmetricSpanFitPlaceDashesAtBothEndsOfNonContinuousLines() {
        StrokeStyle hidden = LineGroup.Group050.Stroke(LineRole.Hidden);
        StrokeStyle center = LineGroup.Group050.Stroke(LineRole.Center);
        StrokeStyle outline = LineGroup.Group050.Stroke(LineRole.Outline);

        Assert.Equal(UnitsNet.Length.FromMillimeters(3.75m), hidden.Period);
        Assert.Equal(UnitsNet.Length.Zero, outline.Period);
        Assert.True(outline.FitScale(UnitsNet.Length.FromMillimeters(50)).IsNone);
        Assert.True(hidden.FitScale(UnitsNet.Length.Zero).IsNone);
        Assert.Equal(Some(QuantityValue.One), hidden.FitScale(hidden.Period * 3 + hidden.Pattern.Head));
        Assert.Equal(
            toSeq(hidden.Pattern).Map(static seg => seg * 50),
            toSeq(hidden.PatternAt(DrawingScale.FromTerms(1, 50).ThrowIfFail())));
        Assert.Equal(LineType.LongDashedDotted, center.Type);
        Assert.Equal(LineGroup.Group050.Stroke(LineRole.Hatching).Width.MinimumGap, LineGroup.Group050.HatchingFor(UnitsNet.Length.FromMillimeters(1)).Pitch);
    }

    [Fact]
    public void EachPracticePlotsItsLinesAtTheWidthsItPublishes()
        => Assert.All(Seq<(SheetSize.Standard Size, LineRole Role, decimal Millimeters)>(
            (SheetSize.Standard.A3, LineRole.Outline, 0.5m), (SheetSize.Standard.A1, LineRole.Outline, 0.7m),
            (SheetSize.Standard.AnsiD, LineRole.Outline, 0.6m), (SheetSize.Standard.AnsiD, LineRole.Hidden, 0.3m),
            (SheetSize.Standard.ArchD, LineRole.Hatching, 0.18m), (SheetSize.Standard.ArchD, LineRole.Dimension, 0.25m),
            (SheetSize.Standard.ArchD, LineRole.Outline, 0.35m), (SheetSize.Standard.ArchD, LineRole.Cut, 0.5m), (SheetSize.Standard.ArchD, LineRole.Border, 0.7m)), static row =>
            Assert.Equal(UnitsNet.Length.FromMillimeters(row.Millimeters), new Sheet(row.Size, SheetOrientation.Landscape).Lines.Stroke(row.Role).Width.Width));

    [Fact]
    public void ObjectsThinAndFadeWithTheirDistanceBehindTheCut() {
        DepthCue cue = DepthCue.Receding(UnitsNet.Length.FromMeters(1)).ThrowIfFail();
        Seq<StrokeStyle> strokes = Seq(0m, 1m, 2m, 4m).Map(distance => cue.Stroke(LineGroup.Ncs, UnitsNet.Length.FromMeters(distance)));

        Assert.Equal([LineWidth.Width050, LineWidth.Width035, LineWidth.Width025, LineWidth.Width018], strokes.Map(static stroke => stroke.Width));
        Assert.Equal(Ratio.FromPercent(50), strokes[3].Screening);
        Assert.Equal(LineType.LongDashedDotted, cue.Stroke(LineGroup.Ncs, UnitsNet.Length.FromMeters(-1)).Type);
    }
}
