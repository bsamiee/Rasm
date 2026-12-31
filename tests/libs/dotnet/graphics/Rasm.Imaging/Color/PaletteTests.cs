using System.Numerics;
using CsCheck;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PaletteTests {
    [Fact]
    public void JoiningOneHueAtTwoExposuresKeepsItsWholeShareAndThePlaceOfTheWidest()
        => Gen.Int[-6, 6].Select(Gen.Int[1, 7]).Sample(static sample => {
            (int stops, int eighths) = sample;
            Vector3 warm = new(0.8f, 0.2f, 0.1f);
            float split = 0.75f * eighths / 8f;
            Palette joined = Palette.Of([
                Shown(warm, split, Vector2.Zero), Shown(new Vector3(0.1f, 0.2f, 0.9f), 0.25f, Vector2.One), Shown(warm * float.Exp2(stops), 0.75f - split, Vector2.UnitX),
            ]).ThrowIfFail().Joined();

            Assert.Collection(joined.Colors,
                first => {
                    Assert.Equal(0.75f, first.Share, 1e-6f);
                    Assert.Equal(Some(split >= 0.75f - split ? Vector2.Zero : Vector2.UnitX), first.Place);
                },
                static second => Assert.Equal(0.25f, second.Share, 1e-6f));
        });

    [Fact]
    public void EqualColorsPastTheMostAnAppearanceHoldsAreMeasuredAsOne() {
        Palette equal = Palette.Of([.. Enumerable.Range(0, 9).Select(static _ => Shown(new Vector3(0.5f), 1f, Vector2.Zero))]).ThrowIfFail();

        imaging_appearance_measurement measured = PictureAppearance.Of(equal).Measurement;

        Assert.Equal((9, 1u), (equal.Colors.Count, measured.color_count));
        Assert.Equal(1f, measured.colors[0].share, 1e-6f);
    }

    private static PaletteColor Shown(Vector3 light, float share, Vector2 place)
        => new(new Unicolour(Gamut.StandardRgb.Configuration, ColourSpace.RgbLinear, light.X, light.Y, light.Z), share) { Place = Some(place) };
}
