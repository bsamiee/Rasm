using CsCheck;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using UnitsNet;
using Xunit;

namespace Rasm.Drafting.Tests.Linework;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LinesTests {
    [Fact]
    public void ARoundPenLeavesDashesOfTwelveWidthsThreeApartAndADotOfOneTouch() {
        LineWidth pen = LineWidth.Width035;

        Assert.Equal([pen.Width * 11, pen.Width * -4], toSeq(LineType.Dashed.Pattern(pen, LineCap.Round)));
        Assert.Equal([UnitsNet.Length.Zero, pen.Width * -4], toSeq(LineType.Dotted.Pattern(pen, LineCap.Round)));
    }

    [Fact]
    public void AFittedLineOpensAndClosesOnAWholeDash()
        => Gen.Int[1, 5_000].Sample(static tenths => {
            StrokeStyle hidden = LineGroup.Group050.Stroke(LineRole.Hidden);
            UnitsNet.Length span = UnitsNet.Length.FromMillimeters(tenths / 10m);
            double cycles = ((span / hidden.FitScale(span).IfNone(QuantityValue.Zero) - hidden.Pattern.Head) / hidden.Period).ToDouble();

            Assert.Equal(double.Max(1d, double.Round(cycles)), cycles, 1e-9);
        });

    [Fact]
    public void EachPracticePlotsItsLinesAtTheWidthsItPublishes()
        => Assert.All(Seq<(SheetSize.Standard Size, LineRole Role, decimal Millimeters)>(
            (SheetSize.Standard.A3, LineRole.Outline, 0.5m), (SheetSize.Standard.A1, LineRole.Outline, 0.7m),
            (SheetSize.Standard.AnsiD, LineRole.Outline, 0.6m), (SheetSize.Standard.AnsiD, LineRole.Hidden, 0.3m),
            (SheetSize.Standard.ArchD, LineRole.Hatching, 0.18m), (SheetSize.Standard.ArchD, LineRole.Dimension, 0.25m),
            (SheetSize.Standard.ArchD, LineRole.Outline, 0.35m), (SheetSize.Standard.ArchD, LineRole.Cut, 0.5m), (SheetSize.Standard.ArchD, LineRole.Border, 0.7m)), static row =>
            Assert.Equal(UnitsNet.Length.FromMillimeters(row.Millimeters), new Sheet(row.Size, SheetOrientation.Landscape).Lines.Stroke(row.Role).Width.Width));
}
