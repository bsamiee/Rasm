using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PagePrintTests {
    private static readonly Sheet s_a1 = new(SheetSize.Standard.A1, SheetOrientation.Landscape);

    private static PagePrint OnA3(double margin) {
        UnitsNet.Length side = UnitsNet.Length.FromMillimeters(margin);
        PrintPaper paper = PrintPaper.Of(new Sheet(SheetSize.Standard.A3, SheetOrientation.Landscape)) with { Margins = new PrinterMargins(side, side, side, side) };
        return PagePrint.Validated(s_a1.Extent, paper, DrawingScale.FromTerms(1, 2).ThrowIfFail(), density: 600d).ThrowIfFail();
    }

    [Fact]
    public void AHalfSizeSheetLosesAQuarterMillimeterAtEachEndAndKeepsItsFrame() {
        PagePrint print = OnA3(margin: 4.2d);
        Assert.Equal(-0.25d, print.Extent.Left.Millimeters.ToDouble(), 9);
        Assert.Equal(420.5d, print.Extent.Width.Millimeters.ToDouble(), 9);
        Assert.False(print.Keeps(new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, s_a1.Extent.Width, s_a1.Extent.Height)));
        Assert.True(print.Keeps(s_a1.DrawingSpace));
    }

    [Theory]
    [InlineData(4.2d, 2)]
    [InlineData(5d, 5)]
    public void AFittedSheetTakesTheNextScaleOnceThePrinterCannotReachItsFrame(double margin, int reduction)
        => Assert.Equal(Some(DrawingScale.FromTerms(1, reduction).ThrowIfFail()),
            OnA3(margin).Fitted(ScaleSeries.Iso5455, s_a1.DrawingSpace).Map(static print => print.Scale));

    [Fact]
    public void AFrameThatOnlyJustFitsIsLostOnceAShortPrinterNeedsItStretched() {
        PagePrint print = OnA3(margin: 4.2d);
        PrinterStretch stretch = PrinterStretch.Measured((UnitsNet.Length.FromMillimeters(200), UnitsNet.Length.FromMillimeters(200)),
            (UnitsNet.Length.FromMillimeters(198), UnitsNet.Length.FromMillimeters(200))).ThrowIfFail();
        SheetBounds frame = s_a1.DrawingSpace;
        Assert.True(print.Keeps(frame));
        Assert.False((print with { Stretch = stretch }).Keeps(frame));
        Assert.Equal(print.OnPaper(frame), (print with { Stretch = stretch }).OnPaper(frame));
    }

    [Theory]
    [InlineData(true, 210d, 297d)]
    [InlineData(false, 297d, 210d)]
    public void ASheetTurnsTheFormItsOwnWayAndTakesTheSmallestPaperAtTheLargestScale(bool upright, double width, double height) {
        PrinterMargins margins = PrinterMargins.None;
        Seq<PrinterForm> forms = Seq((Name: "A3", Short: 297d, Long: 420d), (Name: "A4", Short: 210d, Long: 297d)).Map(form => new PrinterForm(form.Name,
            UnitsNet.Length.FromMillimeters(form.Short), UnitsNet.Length.FromMillimeters(form.Long),
            HashMap((SheetOrientation.Portrait, margins), (SheetOrientation.Landscape, margins))));
        Sheet sheet = new(SheetSize.Standard.A4, upright ? SheetOrientation.Portrait : SheetOrientation.Landscape);
        ScaleSeries reductions = ScaleSeries.Validated([DrawingScale.Full, DrawingScale.FromTerms(1, 2).ThrowIfFail()], static scale => Some(scale.ToString())).ThrowIfFail();
        PagePrint print = Assert.Single(PagePrint.Fitted(sheet.Extent, sheet.DrawingSpace, forms.Choose(form => form.Turned(sheet.Extent)), reductions, density: 600d).ToSeq());
        Assert.Equal(DrawingScale.Full, print.Scale);
        Assert.Equal((width, height), (print.Paper.Width.Millimeters.ToDouble(), print.Paper.Height.Millimeters.ToDouble()));
    }

    [Fact]
    public void ADotOnAHalfSizePrintCoversFortyDotsOfWallInATwentiethScaleDetail()
        => Assert.Equal(40d * 25.4d / 600d, OnA3(margin: 4.2d).Dot(DrawingScale.FromTerms(1, 20).ThrowIfFail()).Millimeters.ToDouble(), 9);

    [Theory]
    [InlineData(0d, 0d, 600d)]
    [InlineData(841d, 210d, 600d)]
    [InlineData(841d, 0d, 0d)]
    public void AnEmptyPageAPaperOfMarginsAndAZeroDensityAreRefused(double width, double margin, double density) {
        UnitsNet.Length side = UnitsNet.Length.FromMillimeters(margin);
        PrintPaper paper = new(UnitsNet.Length.FromMillimeters(420), UnitsNet.Length.FromMillimeters(297)) { Margins = new PrinterMargins(side, side, side, side) };
        _ = Expect.FailedReason(PagePrint.Validated((UnitsNet.Length.FromMillimeters(width), UnitsNet.Length.FromMillimeters(594)), paper, DrawingScale.Full, density), RhinoReason.OutOfRange);
    }

    [Fact]
    public void AShortReadingStretchesThatAxisAloneByWhatThePrinterLost() {
        UnitsNet.Length height = UnitsNet.Length.FromMillimeters(100);
        PrinterStretch stretch = PrinterStretch.Measured((UnitsNet.Length.FromMillimeters(200), height), (UnitsNet.Length.FromMillimeters(199), height)).ThrowIfFail();
        Assert.Equal(200d / 199d, stretch.Horizontal, 12);
        Assert.Equal(1d, stretch.Vertical);
    }
}
