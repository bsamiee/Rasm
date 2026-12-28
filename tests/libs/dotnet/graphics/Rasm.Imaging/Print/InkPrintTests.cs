using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InkPrintTests {
    private static readonly EffectContext s_poster = EffectSamples.Context() with { PrintWidth = Some(UnitsNet.Length.FromMillimeters(420m)) };

    public static TheoryData<InkPrint, Option<(PixelExtent, Point)>, float, Vector2> Sheets { get; } = new() {
        { InkPrint.Default, None, 0.42f / 320f, Vector2.Zero },
        { InkPrint.Default with { Width = Some(UnitsNet.Length.FromMillimeters(100m)) }, None, 0.1f / 320f, Vector2.Zero },
        { InkPrint.Default, Some((PixelExtent.Validated(1280, 720).ThrowIfFail(), new Point(960, 540))), 0.42f / 1280f, new Vector2(480f, 270f) * (0.42f / 1280f) },
    };

    [Theory]
    [MemberData(nameof(Sheets), DisableDiscoveryEnumeration = true)]
    public void APictureOrATileOfItPrintsAtTheWidthOnPaperInItsOwnPlace(InkPrint print, Option<(PixelExtent, Point)> window, float texel, Vector2 center) {
        SheetView view = print.Printed(new Picture.Frame(), s_poster with { Window = window }).ThrowIfFail().View;

        Assert.Equal(texel, view.TexelSize, 1e-9f);
        Expect.Close(center, view.Center, 1e-6d);
    }

    [Fact]
    public void APrintIsDrawnInWindowsUntilTheWholePictureDecidesItsRows() {
        Assert.True(InkPrint.Default.Reach(s_poster).Exists(static reach => reach.Pixels > 0));
        Assert.True(InkPrint.AlongForm.Reach(s_poster).IsNone);
    }
}
