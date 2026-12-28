using System.Numerics;
using System.Text.Json;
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

    // --- [SEEDS]

    [Fact]
    public void Seed37OfTheBalancedRangesIsTheSetupEveryHostDraws() {
        ReferenceLighting drawn = ReferenceDistribution.Items.Find(static held => held.Title is "Balanced").Map(static held => held.Ranges.Drawn(37u)).ValueUnsafe();

        Assert.Equal(new Vector3(0.3f, 0.5f, 1f), drawn.Tint.Color);
        Expect.Close(new Vector4(0.257373f, 0.023215f, 0.071378f, 0.350685f), new Vector4(drawn.Level, drawn.Gradient.X, drawn.Gradient.Y, drawn.Vignette), 2e-6);
        Assert.Equal(0.176722f, drawn.Rim.Map(static rim => rim.Amount).IfNone(0f), 2e-6f);
        Assert.Equal(Some(new Blinds(5f, 0.45f)), drawn.Blinds);
        Assert.Equal(Some(new Dapples(12, 37u, 8f, 14f, 0.3f, 0.5f)), drawn.Dapples);
        Assert.Equal([new(0.2f, 0.72f, 0.72f), new(1f, 0.5f, 0.2f), new(0.45f, 0.95f, 0.5f)], drawn.Highlights.Map(static lamp => lamp.Gel.Color));
        Assert.All(drawn.Highlights.Zip(Seq(
            new Vector4(0.092843f, -0.44668f, 1.999773f, 0.856975f), new Vector4(0.59906f, 0.426122f, 0.819887f, 0.563762f), new Vector4(0.28922f, -0.570375f, 1.802891f, 0.705718f))),
            static row => Expect.Close(row.Item2, new Vector4(row.Item1.Center, row.Item1.Sharpness, row.Item1.Intensity), 2e-6));
    }

    // --- [PHOTOGRAPHS]

    [Fact]
    public void AWarmLampAtTheUpperLeftOfATexturedPhotographIsFoundWithItsPlaceAndColor() {
        PixelFrame photograph = Photograph(static at => new Vector3(0.06f) + 1.1f * float.Exp(-1.6f * Vector2.DistanceSquared(at, new(-0.5f, 0.45f))) * new Vector3(1f, 0.78f, 0.5f));

        ReferenceLighting found = ReferenceLighting.Of(photograph, PictureRegion.Whole(s_extent)).ThrowIfFail();

        Highlight lamp = found.Highlights[0];
        Expect.Close(new Vector2(-0.5f, 0.45f), lamp.Center, 0.12);
        Expect.Close(new Vector3(1f, 0.78f, 0.5f), lamp.Gel.Color, 0.03);
        Assert.InRange(lamp.Intensity, 0.95f, 1.25f);
        Assert.InRange(found.Level, 0.02f, 0.1f);
    }

    [Fact]
    public void ABlackPhotographGivesASetupWithoutLight() {
        ReferenceLighting found = ReferenceLighting.Of(Photograph(static _ => Vector3.Zero), PictureRegion.Whole(s_extent)).ThrowIfFail();

        Assert.Equal((0f, Gel.Neutral), (found.Level, found.Tint));
        Assert.Empty(found.Highlights);
    }

    [Theory]
    [InlineData(4000f)]
    [InlineData(float.PositiveInfinity)]
    public void ASunIsALampAtItsPlaceAndTheRestOfThePhotographKeepsItsLight(float sun) {
        PixelFrame photograph = Photograph(at => new Vector3(
            Vector2.Distance(at, new(-0.5f, 0.6f)) < 0.05f ? sun : Vector2.Distance(at, new(0.7f, -0.6f)) < 0.01f ? float.NaN : 0.2f));

        ReferenceLighting found = ReferenceLighting.Of(photograph, PictureRegion.Whole(s_extent), lamps: 1).ThrowIfFail();

        Highlight lamp = found.Highlights[0];
        Expect.Close(new Vector2(-0.5f, 0.6f), lamp.Center, 0.03);
        Assert.InRange(found.Level, 0.18f, 0.22f);
        Assert.InRange(lamp.Intensity * float.Pi / (4f * lamp.Sharpness), 7f, float.IsFinite(sun) ? 9f : float.MaxValue);
    }

    // --- [FILES]

    [Fact]
    public void ASetupWrittenByHandTakesAGelAndAPartByNameAndIsSavedInFull() {
        const string Text = """{"tint":"cool","level":0.1,"rim":{"base":"edge","amount":0.25},"highlights":[{"center":[-0.5,0.45],"sharpness":2,"intensity":1,"gel":{"color":[1,0.5,0.25]}}]}""";

        ReferenceLighting read = JsonSerializer.Deserialize(Text, ReferenceLighting.Json)!;

        Assert.Equal(new Vector3(0.6f, 0.72f, 1f), read.Tint.Color);
        Assert.Equal(Some(new Rim(0.25f, 0.5f, 1.4f, Gel.Neutral)), read.Rim);
        string saved = JsonSerializer.Serialize(read, ReferenceLighting.Json);
        Assert.Contains("\"rim\":{\"amount\":0.25,\"radius\":0.5,\"falloff\":1.4,\"gel\":{\"color\":[1,1,1]}}", saved, StringComparison.Ordinal);
        Assert.Equal(read, JsonSerializer.Deserialize(saved, ReferenceLighting.Json));
    }

    [Theory]
    [InlineData("""{"tint":"tungsten"}""")]
    [InlineData("""{"tint":"cool","brightness":2}""")]
    [InlineData("""{"tint":"cool","gradient":[1]}""")]
    public void ASetupNamingWhatNoHostKnowsIsRefused(string text) => Assert.ThrowsAny<JsonException>(() => JsonSerializer.Deserialize(text, ReferenceLighting.Json));

    [Fact]
    public void EverySetupOfTheDocumentIsReadWithItsFamily()
        => Assert.Equal(
            [(10, ReferenceFamily.Studio), (11, ReferenceFamily.Sky), (7, ReferenceFamily.Portrait), (9, ReferenceFamily.Cinematic), (10, ReferenceFamily.Environment)],
            ReferencePreset.Items.AsEnumerable().GroupBy(static preset => preset.Family).Select(static group => (group.Count(), group.Key)));
}
