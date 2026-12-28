using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectContextTests {
    private static readonly Point s_origin = new(200, 100);
    private static readonly EffectContext s_whole = EffectSamples.Context() with { Extent = PixelExtent.Validated(640, 360).ThrowIfFail() };
    private static readonly EffectContext s_window = s_whole with { Extent = PixelExtent.Validated(160, 90).ThrowIfFail(), Window = Some((s_whole.Extent, s_origin)) };
    private static readonly FieldPlacement s_placement = new(new UnitPoint(Fraction.Clamped(0.3f), Fraction.Clamped(0.6f)), UnitsNet.Angle.FromDegrees(30d));

    [Fact]
    public void APixelOfAWindowLiesWhereItLiesInTheWholePicture() {
        Vector2 pixel = new(12.5f, 40.5f);

        Expect.Close(Vector2.Transform(pixel + new Vector2(s_origin.X, s_origin.Y), s_whole.Frame(s_placement)), Vector2.Transform(pixel, s_window.Frame(s_placement)), 1e-5d);
    }

    [Fact]
    public void APlaceReadsTheSamePixelThroughAWindow() {
        Vector2 place = new(0.1f, -0.05f);

        Expect.Close(s_whole.Extent.Point(Vector2.Transform(place, s_whole.Shares(s_placement))) - new Vector2(s_origin.X, s_origin.Y),
            s_window.Extent.Point(Vector2.Transform(place, s_window.Shares(s_placement))), 1e-3d);
    }
}
