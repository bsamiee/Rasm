using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Display.Capture;
using Xunit;

namespace Rasm.RhinoCommon.Display.Pure.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PagePrintTests {
    [Theory]
    [InlineData(4.2d, 2)]
    [InlineData(5d, 5)]
    public void AFittedSheetTakesTheNextScaleOnceThePrinterCannotReachItsFrame(double margin, int reduction) {
        Sheet sheet = new(SheetSize.A1, SheetOrientation.Landscape);
        UnitsNet.Length side = UnitsNet.Length.FromMillimeters(margin);
        PrintPaper paper = PrintPaper.Of(new Sheet(SheetSize.A3, SheetOrientation.Landscape));

        Assert.Equal(Some(DrawingScale.FromTerms(1, reduction).ThrowIfFail()),
            PagePrint.Fitted(sheet.Extent, sheet.DrawingSpace, Seq(paper with { Printable = paper.Printable.Inset(side) }), ScaleSeries.Iso5455, density: 600d).Bind(static print => print.Scale));
    }
}
