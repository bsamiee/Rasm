using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LightFitTests {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(240, 160).ThrowIfFail();

    [Theory]
    [InlineData(4000f, 7f, 9f)]
    [InlineData(400000f, 700f, 900f)]
    [InlineData(float.PositiveInfinity, 7f, float.MaxValue)]
    public void ASunIsALampAtItsPlaceAndTheRestOfThePhotographKeepsItsLight(float sun, float minimum, float maximum) {
        PixelFrame photograph = Photograph(at => new Vector3(
            Vector2.Distance(at, new(-0.5f, 0.6f)) < 0.05f ? sun : Vector2.Distance(at, new(0.7f, -0.6f)) < 0.01f ? float.NaN : 0.2f));

        LightingSetup found = LightingSetup.Of(photograph, PictureRegion.Whole(s_extent), lamps: 1).ThrowIfFail();

        LightRigLamp lamp = Assert.Single(found.Lamps);
        Vector3 toward = lamp.Toward;
        float wide = (float)lamp.Size.Radians / float.Pi;
        float sharpness = 1f / (8f / (float.Pi * float.Pi) + 0.5f * wide * wide) + float.Pi * float.Pi / 8f * lamp.Focus;
        Expect.Close(new Vector2(-0.5f, 0.6f), 2f * float.AcosPi(toward.Z) * Vector2.Normalize(new Vector2(toward.X, toward.Y)), 0.03);
        Assert.InRange(found.Sky.Level, 0.18f, 0.22f);
        Assert.InRange(float.Exp2(lamp.Stops) * float.Pi / (4f * sharpness), minimum, maximum);
    }

    private static PixelFrame Photograph(Func<Vector2, Vector3> light)
        => new(default, s_extent, s_extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb),
            PixelSamples.Fill(s_extent.Width, s_extent.Height, at => new Vector4(
                light(new((2f * at.X + 1f) / s_extent.Width - 1f, 1f - (2f * at.Y + 1f) / s_extent.Height)) * ((at.X + at.Y) % 2 is 0 ? 1.4f : 0.6f), 1f)));
}
