using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ReferenceLightingTests {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(240, 160).ThrowIfFail();

    private static PixelFrame Photograph(Func<Vector2, Vector3> light)
        => new(default, s_extent, s_extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.StandardRgb)),
            PixelSamples.Fill(s_extent.Width, s_extent.Height, at => new Vector4(
                light(new((2f * at.X + 1f) / s_extent.Width - 1f, 1f - (2f * at.Y + 1f) / s_extent.Height)) * ((at.X + at.Y) % 2 is 0 ? 1.4f : 0.6f), 1f)));

    [Theory]
    [InlineData(4000f)]
    [InlineData(float.PositiveInfinity)]
    public void ASunIsALampAtItsPlaceAndTheRestOfThePhotographKeepsItsLight(float sun) {
        PixelFrame photograph = Photograph(at => new Vector3(
            Vector2.Distance(at, new(-0.5f, 0.6f)) < 0.05f ? sun : Vector2.Distance(at, new(0.7f, -0.6f)) < 0.01f ? float.NaN : 0.2f));

        ReferenceLighting found = ReferenceLighting.Of(photograph, PictureRegion.Whole(s_extent), lamps: 1).ThrowIfFail();

        Highlight lamp = found.Highlights[0];
        Expect.Close(new Vector2(-0.5f, 0.6f), new Vector2(lamp.CenterAcross, lamp.CenterUp), 0.03);
        Assert.InRange(found.Level, 0.18f, 0.22f);
        Assert.InRange(lamp.Intensity * float.Pi / (4f * lamp.Sharpness), 7f, float.IsFinite(sun) ? 9f : float.MaxValue);
    }
}
