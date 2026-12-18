using UnitsNet;
using UnitsNet.Units;
using Xunit;

namespace Rasm.Drafting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LetteringTests {

    // --- [TYPOGRAPHY]

    [Fact]
    public void EachLetteringFormSpacesItsStrokesAndLinesInTheIso3098ProportionsOfItsCapitalHeight()
        => Assert.All(Seq<(LetteringForm Form, int Parts, int Lowercase, int Baseline)>((LetteringForm.TypeA, 14, 10, 21), (LetteringForm.TypeB, 10, 7, 15)), static row => {
            StyleMetrics style = new(SheetSize.Standard.A3, DraftingConvention.Iso, DrawingScale.Full, row.Form);

            Assert.Equal(QuantityValue.FromTerms(1, row.Parts), row.Form.StrokeRatio);
            Assert.Equal(QuantityValue.FromTerms(row.Lowercase, row.Parts), row.Form.LowercaseRatio);
            Assert.Equal(QuantityValue.FromTerms(row.Baseline, row.Parts), row.Form.LineSpacingRatio);
            Assert.Equal(style.Height * QuantityValue.FromTerms(1, row.Parts), style.LineThickness);
            Assert.Equal(style.Height * QuantityValue.FromTerms(row.Lowercase, row.Parts), style.LowercaseHeight);
            Assert.Equal(style.Height - style.LowercaseHeight, style.DescenderHeight);
            Assert.Equal(style.Height * QuantityValue.FromTerms(2, row.Parts), style.CharacterSpacing);
            Assert.Equal(style.Height * QuantityValue.FromTerms(6, row.Parts), style.WordSpacing);
            Assert.Equal(style.Height * QuantityValue.FromTerms(row.Baseline, row.Parts), style.BaselineSpacing);
            Assert.Equal(style.Height * 2, DraftingConvention.Iso.Lettering.TitleHeight(SheetSize.Standard.A3));
        });

    // --- [PRECISION_AND_PLACEMENT]

    [Fact]
    public void UnitAppropriatePrecisionDerivesFromPlottedStrokeResolutionAtScale() {
        StyleMetrics isoAt50 = new(SheetSize.Standard.A3, DraftingConvention.Iso, DrawingScale.FromTerms(1, 50).ThrowIfFail());
        StyleMetrics isoFull = new(SheetSize.Standard.A3, DraftingConvention.Iso, DrawingScale.Full);
        StyleMetrics archQuarter = new(SheetSize.Standard.ArchD, DraftingConvention.Ncs, DrawingScale.FromTerms(1, 48).ThrowIfFail());

        Assert.Equal(0, isoAt50.DecimalPlaces(LengthUnit.Millimeter));
        Assert.Equal(2, isoAt50.DecimalPlaces(LengthUnit.Meter));
        Assert.Equal(1, isoFull.DecimalPlaces(LengthUnit.Millimeter));
        Assert.Equal(UnitsNet.Length.FromMillimeters(0.1m), isoFull.PrecisionStep(LengthUnit.Millimeter));
        Assert.Equal(2, archQuarter.FractionalDenominator(LengthUnit.Inch));
        Assert.Equal(UnitsNet.Length.FromInches(0.5m), archQuarter.PrecisionStep(LengthUnit.Inch, fractional: true));
        Assert.Equal(isoAt50.Scale.ToModel(isoAt50.Height), isoAt50.ModelHeight);
        Assert.Equal(isoAt50.Scale.ToModel(isoAt50.Dimensions.ArrowLength), isoAt50.ModelDimensions.ArrowLength);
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
        StyleMetrics iso = new(SheetSize.Standard.A3, DraftingConvention.Iso, DrawingScale.Full);
        StyleMetrics asme = new(SheetSize.Standard.AnsiB, DraftingConvention.Asme, DrawingScale.Full);
        StyleMetrics ncs = new(SheetSize.Standard.ArchD, DraftingConvention.Ncs, DrawingScale.Full);

        DimensionPlacement inside = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(50), UnitsNet.Length.FromMillimeters(8), Angle.FromDegrees(135));
        DimensionPlacement arrowsOut = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(10), UnitsNet.Length.FromMillimeters(8), Angle.Zero);
        DimensionPlacement textOut = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(7), UnitsNet.Length.FromMillimeters(10), Angle.Zero);
        DimensionPlacement bothOut = iso.PlaceDimension(UnitsNet.Length.FromMillimeters(2), UnitsNet.Length.FromMillimeters(10), Angle.Zero);
        DimensionPlacement unidirectional = asme.PlaceDimension(UnitsNet.Length.FromInches(4), UnitsNet.Length.FromInches(0.5m), Angle.FromDegrees(45));
        DimensionPlacement obliqueInside = ncs.PlaceDimension(UnitsNet.Length.FromInches(4), UnitsNet.Length.FromInches(0.5m), Angle.Zero);

        Assert.Equal((DimensionFit.Inside, Angle.FromDegrees(-45), false, UnitsNet.Length.Zero), (inside.Fit, inside.TextAngle, inside.ArrowsInverted, inside.TailExtension));
        Assert.Equal(iso.Height / 2 + iso.Dimensions.TextGap, inside.TextOffset);
        Assert.Equal((DimensionFit.ArrowsOutside, true), (arrowsOut.Fit, arrowsOut.ArrowsInverted));
        Assert.Equal(iso.Dimensions.ArrowLength + iso.Dimensions.ExtensionOverrun, arrowsOut.TailExtension);
        Assert.Equal((DimensionFit.TextOutside, false), (textOut.Fit, textOut.ArrowsInverted));
        Assert.Equal((DimensionFit.BothOutside, true), (bothOut.Fit, bothOut.ArrowsInverted));
        Assert.Equal((Angle.Zero, UnitsNet.Length.Zero), (unidirectional.TextAngle, unidirectional.TextOffset));
        Assert.Equal(ncs.Dimensions.ExtensionOverrun, obliqueInside.TailExtension);
        Assert.Equal(UnitsNet.Length.FromMillimeters(10) + iso.Dimensions.BaselineSpacing * 2, iso.Dimensions.TierOffset(UnitsNet.Length.FromMillimeters(10), 2));
        Assert.Equal(UnitsNet.Length.FromMillimeters(-10) - iso.Dimensions.BaselineSpacing * 2, iso.Dimensions.TierOffset(UnitsNet.Length.FromMillimeters(-10), 2));
    }
}
