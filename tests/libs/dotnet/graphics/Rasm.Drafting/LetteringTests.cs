using Rasm.Drafting.Sheets;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using UnitsNet;
using UnitsNet.Units;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LetteringTests {
    [Fact]
    public void EachLetteringFormSpacesItsStrokesAndLinesInTheIso3098ProportionsOfItsCapitalHeight()
        => Assert.All(Seq<(LetteringForm Form, int Parts, int Lowercase, int Baseline)>((LetteringForm.TypeA, 14, 10, 21), (LetteringForm.TypeB, 10, 7, 15)), static row => {
            StyleMetrics style = StyleMetrics.Validated(SheetSize.Standard.A3, DrawingScale.Full, DraftingConvention.Iso, UnitsNet.Length.FromMillimeters(3.5m), row.Form).ThrowIfFail();

            Assert.Equal(style.Height * QuantityValue.FromTerms(1, row.Parts), style.LineThickness);
            Assert.Equal(style.Height * QuantityValue.FromTerms(row.Lowercase, row.Parts), style.LowercaseHeight);
            Assert.Equal(style.Height - style.LowercaseHeight, style.DescenderHeight);
            Assert.Equal(style.Height * QuantityValue.FromTerms(2, row.Parts), style.CharacterSpacing);
            Assert.Equal(style.Height * QuantityValue.FromTerms(6, row.Parts), style.WordSpacing);
            Assert.Equal(style.Height * QuantityValue.FromTerms(row.Baseline, row.Parts), style.BaselineSpacing);
        });

    [Fact]
    public void LettersKeepTheLeastHeightEachStandardTabulatesForTheSheet()
        => Assert.All(Seq<(SheetSize.Standard Size, UnitsNet.Length Text, UnitsNet.Length Title)>(
            (SheetSize.Standard.A0, UnitsNet.Length.FromMillimeters(3.5m), UnitsNet.Length.FromMillimeters(7)),
            (SheetSize.Standard.A1, UnitsNet.Length.FromMillimeters(2.5m), UnitsNet.Length.FromMillimeters(5)),
            (SheetSize.Standard.AnsiC, UnitsNet.Length.FromInches(0.12m), UnitsNet.Length.FromInches(0.12m)),
            (SheetSize.Standard.AnsiD, UnitsNet.Length.FromInches(0.12m), UnitsNet.Length.FromInches(0.24m))), static row => {
                StyleMetrics style = new(row.Size, DrawingScale.Full);

                Assert.Equal((row.Text, row.Title), (style.Height, style.TitleHeight));
            });

    [Fact]
    public void UnitAppropriatePrecisionDerivesFromPlottedStrokeResolutionAtScale() {
        StyleMetrics isoAt50 = new(SheetSize.Standard.A3, DrawingScale.FromTerms(1, 50).ThrowIfFail());
        StyleMetrics isoFull = new(SheetSize.Standard.A3, DrawingScale.Full);
        StyleMetrics archQuarter = new(SheetSize.Standard.ArchD, DrawingScale.FromTerms(1, 48).ThrowIfFail());

        Assert.Equal(0, isoAt50.DecimalPlaces(LengthUnit.Millimeter));
        Assert.Equal(2, isoAt50.DecimalPlaces(LengthUnit.Meter));
        Assert.Equal(1, isoFull.DecimalPlaces(LengthUnit.Millimeter));
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.1m), isoFull.PrecisionStep(LengthUnit.Millimeter));
        Assert.Equal(4, archQuarter.FractionalDenominator(LengthUnit.Inch));
        Assert.Equal(UnitsNet.Length.FromInches(0.25m), archQuarter.PrecisionStep(LengthUnit.Inch, fractional: true));
    }

    [Theory]
    [InlineData(0, 0)]
    [InlineData(45, 45)]
    [InlineData(90, 90)]
    [InlineData(91, -89)]
    [InlineData(180, 0)]
    [InlineData(270, 90)]
    [InlineData(-90, 90)]
    [InlineData(-135, 45)]
    public void ReadableAnglesKeepAlignedTextUprightFromBottomAndRight(int lineDegrees, int expectedDegrees) {
        Assert.Equal(Angle.FromDegrees(expectedDegrees), StyleMetrics.ReadableAngle(Angle.FromDegrees(lineDegrees), TextOrientation.Aligned));
        Assert.Equal(Angle.Zero, StyleMetrics.ReadableAngle(Angle.FromDegrees(lineDegrees), TextOrientation.Unidirectional));
    }

    [Fact]
    public void DimensionPlacementResolvesAllFourFitStatesAndConventionTextOrientation() {
        StyleMetrics iso = new(SheetSize.Standard.A3, DrawingScale.Full);
        StyleMetrics asme = new(SheetSize.Standard.AnsiB, DrawingScale.Full);
        StyleMetrics ncs = new(SheetSize.Standard.ArchD, DrawingScale.Full);

        DimensionPlacement inside = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(50), (UnitsNet.Length.FromMillimeters(8), iso.Height), Angle.FromDegrees(135));
        DimensionPlacement arrowsOut = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(9), (UnitsNet.Length.FromMillimeters(6), iso.Height), Angle.Zero);
        DimensionPlacement textOut = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(7), (UnitsNet.Length.FromMillimeters(10), iso.Height), Angle.Zero);
        DimensionPlacement bothOut = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(2), (UnitsNet.Length.FromMillimeters(10), iso.Height), Angle.Zero);
        DimensionPlacement unidirectional = asme.PlaceDimension(UnitsNet.Length.FromInches(4), (UnitsNet.Length.FromInches(0.5m), asme.Height), Angle.FromDegrees(45));
        DimensionPlacement obliqueInside = ncs.PlaceDimension(UnitsNet.Length.FromInches(4), (UnitsNet.Length.FromInches(0.5m), ncs.Height), Angle.Zero);

        Assert.Equal((false, false, Angle.FromDegrees(-45), UnitsNet.Length.Zero), (inside.ArrowsOutside, inside.TextOutside, inside.TextAngle, inside.TailExtension));
        Assert.Equal(iso.Height / 2 + iso.Dimensions.TextGap, inside.TextOffset);
        Assert.Equal((true, false), (arrowsOut.ArrowsOutside, arrowsOut.TextOutside));
        Assert.Equal(iso.Dimensions.ArrowLength + iso.Dimensions.ExtensionOverrun, arrowsOut.TailExtension);
        Assert.Equal((false, true), (textOut.ArrowsOutside, textOut.TextOutside));
        Assert.Equal((true, true), (bothOut.ArrowsOutside, bothOut.TextOutside));
        Assert.Equal((Angle.Zero, UnitsNet.Length.Zero), (unidirectional.TextAngle, unidirectional.TextOffset));
        Assert.Equal(ncs.Dimensions.ExtensionOverrun, obliqueInside.TailExtension);
        Assert.Equal(UnitsNet.Length.FromMillimeters(10) + iso.Dimensions.BaselineSpacing * 2, iso.Dimensions.TierOffset(UnitsNet.Length.FromMillimeters(10), 2));
        Assert.Equal(UnitsNet.Length.FromMillimeters(-10) - iso.Dimensions.BaselineSpacing * 2, iso.Dimensions.TierOffset(UnitsNet.Length.FromMillimeters(-10), 2));
    }

    [Fact]
    public void DimensionLinesKeepTheSpacingOfTheirStandard() {
        DimensionMetrics asme = new StyleMetrics(SheetSize.Standard.AnsiB, DrawingScale.Full).Dimensions;
        DimensionMetrics ncs = new StyleMetrics(SheetSize.Standard.ArchD, DrawingScale.Full).Dimensions;
        StyleMetrics iso = new(SheetSize.Standard.A3, DrawingScale.Full);

        Assert.Equal(UnitsNet.Length.FromMillimeters(10), asme.FirstOffset);
        Assert.True(asme.BaselineSpacing >= UnitsNet.Length.FromMillimeters(6));
        Assert.Equal((UnitsNet.Length.FromInches(QuantityValue.FromTerms(9, 16)), UnitsNet.Length.FromInches(QuantityValue.FromTerms(3, 8))), (ncs.FirstOffset, ncs.BaselineSpacing));
        Assert.Equal(LineWidth.Width025.Width * 8, iso.Dimensions.ExtensionOverrun);
    }
}
