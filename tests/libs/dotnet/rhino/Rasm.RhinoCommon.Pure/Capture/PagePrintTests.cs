using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PagePrintTests {
    private static readonly Sheet s_a1 = new(SheetSize.Standard.A1, SheetOrientation.Landscape);

    private static PrintPaper A3(double margin) {
        UnitsNet.Length side = UnitsNet.Length.FromMillimeters(margin);
        return PrintPaper.Of(new Sheet(SheetSize.Standard.A3, SheetOrientation.Landscape)) with { Margins = new PrinterMargins(side, side, side, side) };
    }

    private static PagePrint Halved(double margin) => PagePrint.Validated(s_a1.Extent, A3(margin), DrawingScale.FromTerms(1, 2).ThrowIfFail(), density: 600d).ThrowIfFail();

    [Fact]
    public void AHalfSizeSheetLosesAQuarterMillimeterAtEachEnd() {
        SheetBounds extent = Halved(margin: 4.2d).Extent;
        Assert.Equal(-0.25d, extent.Left.Millimeters.ToDouble(), 9);
        Assert.Equal(420.5d, extent.Width.Millimeters.ToDouble(), 9);
    }

    [Theory]
    [InlineData(4.2d, 2)]
    [InlineData(5d, 5)]
    public void AFittedSheetTakesTheNextScaleOnceThePrinterCannotReachItsFrame(double margin, int reduction)
        => Assert.Equal(Some(DrawingScale.FromTerms(1, reduction).ThrowIfFail()),
            Halved(margin).Fitted(ScaleSeries.Iso5455, s_a1.DrawingSpace).Map(static print => print.Scale));

    [Fact]
    public void AnAxisThatPrintsShortIsStretchedAloneAndLosesAFrameThatOnlyJustFits() {
        UnitsNet.Length side = UnitsNet.Length.FromMillimeters(200);
        PrinterStretch stretch = PrinterStretch.Measured((side, side), (UnitsNet.Length.FromMillimeters(198), side)).ThrowIfFail();
        PagePrint print = Halved(margin: 4.2d);

        Assert.Equal(200d / 198d, stretch.Horizontal, 12);
        Assert.Equal(1d, stretch.Vertical);
        Assert.True(print.Keeps(s_a1.DrawingSpace));
        Assert.False((print with { Stretch = stretch }).Keeps(s_a1.DrawingSpace));
    }

    [Theory]
    [InlineData(true, 210d, 297d)]
    [InlineData(false, 297d, 210d)]
    public void ASheetTurnsTheFormItsOwnWayAndTakesTheSmallestPaperAtTheLargestScale(bool upright, double width, double height) {
        Seq<PrinterForm> forms = Seq((Name: "A3", Short: 297d, Long: 420d), (Name: "A4", Short: 210d, Long: 297d)).Map(static form => new PrinterForm(form.Name,
            UnitsNet.Length.FromMillimeters(form.Short), UnitsNet.Length.FromMillimeters(form.Long),
            HashMap((SheetOrientation.Portrait, PrinterMargins.None), (SheetOrientation.Landscape, PrinterMargins.None))));
        Sheet sheet = new(SheetSize.Standard.A4, upright ? SheetOrientation.Portrait : SheetOrientation.Landscape);

        PagePrint print = Assert.Single(PagePrint.Fitted(sheet.Extent, sheet.DrawingSpace, forms.Choose(form => form.Turned(sheet.Extent)), ScaleSeries.Iso5455, density: 600d).ToSeq());

        Assert.Equal((DrawingScale.Full, width, height), (print.Scale, print.Paper.Width.Millimeters.ToDouble(), print.Paper.Height.Millimeters.ToDouble()));
    }

    [Fact]
    public void ADotOnAHalfSizePrintCoversFortyDotsOfWallInATwentiethScaleDetail()
        => Assert.Equal(40d * 25.4d / 600d, Halved(margin: 4.2d).Dot(DrawingScale.FromTerms(1, 20).ThrowIfFail()).Millimeters.ToDouble(), 9);

    [Theory]
    [InlineData(0d, 0d, 600d)]
    [InlineData(841d, 210d, 600d)]
    [InlineData(841d, 0d, 0d)]
    public void AnEmptyPageAPaperOfMarginsAndAZeroDensityAreRefused(double width, double margin, double density)
        => Expect.FailedReason(PagePrint.Validated((UnitsNet.Length.FromMillimeters(width), UnitsNet.Length.FromMillimeters(594)), A3(margin), DrawingScale.Full, density),
            RhinoReason.OutOfRange);
}
