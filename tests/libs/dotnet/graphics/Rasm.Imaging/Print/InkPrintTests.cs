using System.Drawing;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InkPrintTests {
    private static readonly EffectContext s_poster = EffectSamples.Context() with { PrintWidth = Some(UnitsNet.Length.FromMillimeters(420m)) };

    [Fact]
    public void ALookPrintsAtTheWidthOfThePictureOnPaper() {
        Assert.Equal(0.42f / 320f, Texel(InkPrint.Default, s_poster), 1e-9f);
        Assert.Equal(0.42f / 320f, Texel(InkPrint.Folded, s_poster), 1e-9f);
    }

    [Fact]
    public void ATileKeepsTheWidthOfItsWholePicture()
        => Assert.Equal(0.42f / 1280f, Texel(InkPrint.Default, s_poster with { Window = Some((PixelExtent.Validated(1280, 720).ThrowIfFail(), new Point(320, 180))) }), 1e-9f);

    [Fact]
    public void ALookThatStatesItsWidthKeepsIt()
        => Assert.Equal(0.1f / 320f, Texel(InkPrint.Default with { Width = Some(UnitsNet.Length.FromMillimeters(100m)) }, s_poster), 1e-9f);

    [Fact]
    public void ATilePrintsThePartOfTheSheetItCovers() {
        PrintedSheet corner = Printed(InkPrint.Default, s_poster with { Window = Some((PixelExtent.Validated(1280, 720).ThrowIfFail(), new Point(960, 540))) });
        float texel = 0.42f / 1280f;

        Assert.Equal(480f * texel, corner.Center.X, 1e-6f);
        Assert.Equal(270f * texel, corner.Center.Y, 1e-6f);
    }

    private static float Texel(InkPrint print, EffectContext context) => Printed(print, context).TexelSize;

    private static PrintedSheet Printed(InkPrint print, EffectContext context) => print.Printed(new PixelPass.Frame(), context).ThrowIfFail();
}
