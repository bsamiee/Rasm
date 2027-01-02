using CsCheck;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Sheets;
using UnitsNet;
using UnitsNet.Units;
using Xunit;

namespace Rasm.Drafting.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LetteringTests {
    [Fact]
    public void LettersOfThreeAndAHalfMillimetersTakeTheStrokesAndSpacesOfIso3098()
        => Assert.All(Seq<(LetteringForm Form, decimal Stroke, decimal Lowercase, decimal Descender, decimal Letters, decimal Words, decimal Lines)>(
            (LetteringForm.TypeA, 0.25m, 2.5m, 1m, 0.5m, 1.5m, 5.25m), (LetteringForm.TypeB, 0.35m, 2.45m, 1.05m, 0.7m, 2.1m, 5.25m)), static row => {
                StyleMetrics style = StyleMetrics.Validated(SheetSize.A3, DrawingScale.Full, DraftingConvention.Iso, UnitsNet.Length.FromMillimeters(3.5m), row.Form).ThrowIfFail();

                Assert.All(Seq<(decimal Stated, UnitsNet.Length Drawn)>((row.Stroke, style.LineThickness), (row.Lowercase, style.LowercaseHeight), (row.Descender, style.DescenderHeight),
                    (row.Letters, style.CharacterSpacing), (row.Words, style.WordSpacing), (row.Lines, style.BaselineSpacing)),
                    static length => Assert.Equal(UnitsNet.Length.FromMillimeters(length.Stated), length.Drawn));
            });

    [Fact]
    public void LettersKeepTheLeastHeightEachStandardTabulatesForTheSheet()
        => Assert.All(Seq<(SheetSize Size, UnitsNet.Length Text, UnitsNet.Length Title)>(
            (SheetSize.A0, UnitsNet.Length.FromMillimeters(3.5m), UnitsNet.Length.FromMillimeters(7)),
            (SheetSize.A1, UnitsNet.Length.FromMillimeters(2.5m), UnitsNet.Length.FromMillimeters(5)),
            (SheetSize.AnsiC, UnitsNet.Length.FromInches(0.12m), UnitsNet.Length.FromInches(0.12m)),
            (SheetSize.AnsiD, UnitsNet.Length.FromInches(0.12m), UnitsNet.Length.FromInches(0.24m))), static row => {
                StyleMetrics style = new(row.Size, DrawingScale.Full);

                Assert.Equal((row.Text, row.Title), (style.Height, style.TitleHeight));
            });

    [Fact]
    public void ADimensionIsRoundedToWhatItsPlottedStrokeCanShow() {
        StyleMetrics fiftieth = new(SheetSize.A3, DrawingScale.FromTerms(1, 50).ThrowIfFail());
        StyleMetrics full = new(SheetSize.A3, DrawingScale.Full);
        StyleMetrics quarterInch = StyleMetrics.Validated(SheetSize.ArchD, DrawingScale.FromTerms(1, 48).ThrowIfFail(), DraftingConvention.Ncs, UnitsNet.Length.FromInches(0.12m)).ThrowIfFail();

        Assert.Equal((0, 2, 1), (fiftieth.DecimalPlaces(LengthUnit.Millimeter), fiftieth.DecimalPlaces(LengthUnit.Meter), full.DecimalPlaces(LengthUnit.Millimeter)));
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.1m), full.PrecisionStep(LengthUnit.Millimeter));
        Assert.Equal((2, UnitsNet.Length.FromInches(0.5m)), (quarterInch.FractionalDenominator(LengthUnit.Inch), quarterInch.PrecisionStep(LengthUnit.Inch, fractional: true)));
    }

    [Fact]
    public void VerticalDimensionsRotateTheirMeasuredWidthAndMoveLongTextPastTheArrow() {
        StyleMetrics style = new(SheetSize.A3, DrawingScale.Full, DraftingConvention.Iso);
        UnitsNet.Length zero = UnitsNet.Length.Zero;
        UnitsNet.Length span = UnitsNet.Length.FromMillimeters(50);
        UnitsNet.Length width = UnitsNet.Length.FromMillimeters(12);
        DrawingLabel aligned = Assert.Single(style.Dimension((zero, zero), (zero, span), zero, "50", width).Labels);
        DrawingLabel beyond = Assert.Single(style.Dimension((zero, zero), (zero, width), zero, "12", span).Labels);
        DrawingLabel level = Assert.Single(style.Dimension((zero, zero), (zero, span), zero, "50", width, ReadingDirection.Unidirectional).Labels);
        SheetBounds bounds = Assert.Single(new DrawingMarks(Labels: [aligned]).Bounds.ToSeq());

        Assert.Equal(90d, aligned.Angle.Degrees.ToDouble(), 1e-10);
        Assert.Equal(style.Height.Millimeters.ToDouble(), bounds.Width.Millimeters.ToDouble(), 1e-10);
        Assert.Equal(width.Millimeters.ToDouble(), bounds.Height.Millimeters.ToDouble(), 1e-10);
        Assert.True(beyond.At.Y > width + span / 2);
        Assert.Equal((Angle.Zero, (zero, span / 2)), (level.Angle, level.At));
    }

    [Fact]
    public void TextAlongALineReadsFromTheBottomOrTheRightOfTheSheet()
        => Gen.Int[-720, 720].Sample(static line => {
            double readable = StyleMetrics.ReadableAngle(Angle.FromDegrees(line)).Degrees.ToDouble();

            Assert.True(readable is > -90d and <= 90d);
            Assert.Equal(0d, (line - readable) % 180d);
        });

    [Theory]
    [InlineData(50d, 8d, false, false, 0d)]
    [InlineData(9d, 6d, true, false, 4.5d)]
    [InlineData(7d, 10d, false, true, 0d)]
    [InlineData(2d, 10d, true, true, 4.5d)]
    public void ADimensionTooShortForBothKeepsItsTextInsideBeforeItsArrows(double span, double text, bool arrowsOutside, bool textOutside, double tail) {
        StyleMetrics style = new(SheetSize.A3, DrawingScale.Full);

        Assert.Equal((arrowsOutside, textOutside, Angle.FromDegrees(-45), UnitsNet.Length.FromMillimeters(1.75m), UnitsNet.Length.FromMillimeters(tail)),
            style.PlaceDimension(UnitsNet.Length.FromMillimeters(span), (UnitsNet.Length.FromMillimeters(text), style.Height), Angle.FromDegrees(135)));
    }

    [Fact]
    public void AsmeTextStaysLevelInsideItsLineAndAnObliqueStrokeRunsPastIt() {
        StyleMetrics asme = new(SheetSize.AnsiB, DrawingScale.Full);
        StyleMetrics ncs = new(SheetSize.ArchD, DrawingScale.Full);
        (UnitsNet.Length span, UnitsNet.Length text) = (UnitsNet.Length.FromInches(4), UnitsNet.Length.FromInches(0.5m));

        (_, _, Angle level, UnitsNet.Length offset, _) = asme.PlaceDimension(span, (text, asme.Height), Angle.FromDegrees(45));

        Assert.Equal((Angle.Zero, UnitsNet.Length.Zero), (level, offset));
        Assert.Equal(ncs.Dimensions.ExtensionOverrun, ncs.PlaceDimension(span, (text, ncs.Height), Angle.Zero).TailExtension);
    }

    [Fact]
    public void DimensionLinesStepAwayFromTheObjectOnEitherSide() {
        DimensionMetrics dimensions = new StyleMetrics(SheetSize.A3, DrawingScale.Full).Dimensions;
        UnitsNet.Length first = UnitsNet.Length.FromMillimeters(10);

        Assert.Equal((first + dimensions.BaselineSpacing * 2, -first - dimensions.BaselineSpacing * 2), (dimensions.TierOffset(first, 2), dimensions.TierOffset(-first, 2)));
    }
}
