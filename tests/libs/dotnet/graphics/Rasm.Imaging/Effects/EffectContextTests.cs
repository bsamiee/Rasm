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
    [Fact]
    public void AWindowPlacesAFieldWhereTheWholePictureDoes() {
        Point origin = new(200, 100);
        EffectContext whole = EffectSamples.Context() with { Extent = PixelExtent.Validated(640, 360).ThrowIfFail() };
        EffectContext window = whole with { Extent = PixelExtent.Validated(160, 90).ThrowIfFail(), Window = Some((whole.Extent, origin)) };
        FieldPlacement placement = new(new UnitPoint(Fraction.Clamped(0.3f), Fraction.Clamped(0.6f)), UnitsNet.Angle.FromDegrees(30d));
        Vector2 pixel = new(12.5f, 40.5f);

        Vector2 place = Vector2.Transform(pixel, window.Frame(placement));

        Expect.Close(Vector2.Transform(pixel + new Vector2(origin.X, origin.Y), whole.Frame(placement)), place, 1e-5d);
        Expect.Close(pixel, window.Extent.Point(Vector2.Transform(place, window.Shares(placement))), 1e-3d);
    }
}
