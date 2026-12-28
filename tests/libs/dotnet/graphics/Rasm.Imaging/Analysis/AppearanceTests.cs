using System.Drawing;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AppearanceSearchTests {
    private const int Side = 256;
    private static readonly PixelContent s_light = new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.StandardRgb));
    private static readonly PixelExtent s_extent = PixelExtent.Validated(Side, Side).ThrowIfFail();
    private static readonly Unicolour s_black = new(ColourSpace.Oklab, 0d, 0d, 0d);
    private static readonly Unicolour s_white = new(ColourSpace.Oklab, 1d, 0d, 0d);

    // --- [FIXTURES]

    private static float Drawn(int x, int y, int seed)
        => float.ScaleB(unchecked(ShadingTypes.mixed_word(ShadingTypes.mixed_word(ShadingTypes.mixed_word((uint)seed) + (uint)x) + (uint)y)) >> 8, -24);

    private static PixelFrame Wall(float width, int seed, bool turned = false, float light = 1f)
        => new(default, s_extent, s_extent, s_light, PixelSamples.Fill(Side, Side, at => {
            (int x, int y) = turned ? (at.Y, at.X) : (at.X, at.Y);
            const float Length = 0.225f, Course = 0.075f, Joint = 0.01f;
            float meters = width / Side;
            int row = (int)((y + 0.5f) * meters / Course);
            float across = (x + 0.5f) * meters + row % 2 * Length / 2f;
            bool face = across % Length > Joint && (y + 0.5f) * meters % Course > Joint;
            float grit = 0.8f + 0.4f * Drawn(x, y, seed + 1);
            Vector3 color = face ? new Vector3(0.32f, 0.12f, 0.08f) * (0.7f + 0.6f * Drawn((int)(across / Length), row, seed)) : new Vector3(0.5f, 0.46f, 0.4f);
            return new Vector4(light * grit * color, 1f);
        }));

    private static Appearance Measured(PixelFrame picture, double width = 0d)
        => Appearance.Measured(picture, PictureRegion.Whole(picture.Extent) with { Width = width > 0d ? Some(UnitsNet.Length.FromMeters(width)) : None }).ThrowIfFail();

    // --- [RANKING]

    [Fact]
    public void AnotherWallAtTheTrueSizeRanksAboveTheSamePictureClaimedAtThreeTimesTheSize() {
        PixelFrame photo = Wall(width: 1.5f, seed: 1);
        Seq<(string Name, Appearance Look)> walls = [("three times", Measured(photo, 4.5d)), ("true size", Measured(Wall(width: 1.2f, seed: 7), 1.2d))];

        var ranked = AppearanceSearch.Default.Rank(Measured(photo, 1.5d), walls, static wall => wall.Look);

        Assert.Equal(["true size", "three times"], ranked.Map(static row => row.Item.Name));
        Assert.InRange(ranked[1].Difference.Texture.Bind(static texture => texture.Coarseness).IfNone(0f), 3f / float.Exp2(0.25f), 3f * float.Exp2(0.25f));
    }

    [Fact]
    public void APhotoOfUnknownSizeTakesTheSizeOfThePictureItMatchesAndSaysNothingOfCoarseness() {
        PixelFrame photo = Wall(width: 1.5f, seed: 1);

        TextureDifference found = AppearanceSearch.Default.Difference(Measured(photo), Measured(photo, 4.5d)).Texture.IfNone(static () => throw new InvalidOperationException());

        Assert.True(found.Coarseness.IsNone);
        Expect.Close(4.5d, found.ImpliedWidth.Map(static width => (double)width.Meters).IfNone(0d), 1e-3d, static (expected, actual) => double.Abs(actual - expected));
    }

    [Fact]
    public void AWallStoodOnItsEndMatchesAfterAQuarterTurnAndDiffersWhereDirectionCounts() {
        (Appearance laid, Appearance stood) = (Measured(Wall(width: 1.5f, seed: 1), 1.5d), Measured(Wall(width: 1.5f, seed: 5, turned: true), 1.5d));

        AppearanceDifference turned = AppearanceSearch.Default.Difference(laid, stood);

        Assert.Equal(90d, turned.Texture.Map(static texture => (double)texture.Turn.Degrees).IfNone(0d), 1e-3d);
        Assert.True((AppearanceSearch.Default with { Upright = true }).Difference(laid, stood).Distance > turned.Distance);
    }

    // --- [COLOR]

    [Fact]
    public void MovingAFifthOfAPictureCostsAFifthOfRepaintingItAll() {
        AppearanceSearch exact = AppearanceSearch.Default with { Stops = 0f, Tint = 0f };
        float all = exact.Difference(Appearance.Of(Palette.Of(s_black)), Appearance.Of(Palette.Of(s_white))).Color.Distance;

        ColorDifference found = exact.Difference(Mix(60d, 40d), Mix(4d, 6d)).Color;

        Assert.Equal(0.2f, found.Distance / all, 1e-4f);
        Assert.Equal([0.4f, 0.4f, 0.2f], found.Matches.Map(static match => float.Round(match.Share, 4)));

        static Appearance Mix(double black, double white) => Appearance.Of(Palette.Of([(s_black, black), (s_white, white)]).ThrowIfFail());
    }

    [Fact]
    public void AShareLeftUnmatchedForgivesTheMortar() {
        Appearance wall = Appearance.Of(Palette.Of([(s_black, 3d), (s_white, 1d)]).ThrowIfFail());

        Assert.Equal(0f, (AppearanceSearch.Default with { Stops = 0f, Tint = 0f, Unmatched = 0.25f }).Difference(Appearance.Of(Palette.Of(s_black)), wall).Color.Distance, 1e-4f);
    }

    [Fact]
    public void HalfTheLightReadsAsAboutOneStopAndNotAsAnotherColor() {
        (Appearance dim, Appearance lit) = (Measured(Wall(width: 1.5f, seed: 1, light: 0.5f)), Measured(Wall(width: 1.5f, seed: 1)));

        ColorDifference found = AppearanceSearch.Default.Difference(dim, lit).Color;

        Assert.InRange(found.Stops, 0.75f, 1.05f);
        Assert.True(found.Distance < (AppearanceSearch.Default with { Stops = 0f, Tint = 0f }).Difference(dim, lit).Color.Distance);
    }

    // --- [REGIONS]

    [Fact]
    public void FourCornersOfATiltedPanelGiveBackItsProportion() {
        PixelExtent photo = PixelExtent.Validated(4000, 3000).ThrowIfFail();
        Matrix4x4 pose = Matrix4x4.CreateFromYawPitchRoll(0.6f, 0.35f, 0f) * Matrix4x4.CreateTranslation(0.2f, -0.1f, 4f);

        PictureRegion region = PictureRegion.Straightened(FrameQuad.Validated(Seen(-1.2f, -0.5f), Seen(1.2f, -0.5f), Seen(1.2f, 0.5f), Seen(-1.2f, 0.5f)).ThrowIfFail(), photo);

        Assert.Equal(2.4f, region.Proportion, 0.01f);

        Vector2 Seen(float x, float y) {
            Vector3 at = Vector3.Transform(new Vector3(x, y, 0f), pose);
            return new Vector2(at.X, at.Y) / at.Z * 3000f + new Vector2(2000f, 1500f);
        }
    }

    [Theory]
    [InlineData(150f, 100f)]
    [InlineData(50f, 200f)]
    public void ALineOfKnownLengthGivesTheWidthWhicheverWayItRuns(float x, float y)
        => Assert.Equal(2d, PictureRegion.Of(new RectangleF(20f, 40f, 400f, 200f))
            .Bind(region => region.Sized(new Vector2(50f, 100f), new Vector2(x, y), UnitsNet.Length.FromMeters(0.5d)))
            .Map(static region => region.Width.Map(static width => (double)width.Meters).IfNone(0d)).ThrowIfFail(), 1e-5d);

    [Fact]
    public void ARegionOutsideThePictureHasNothingToMeasure()
        => _ = Expect.FailedReason(PictureRegion.Of(new RectangleF(1000f, 1000f, 64f, 64f)).Bind(static region => Appearance.Measured(Wall(width: 1.5f, seed: 1), region)), ImagingReason.NoSamples);

    // --- [STORAGE]

    [Fact]
    public void AStoredAppearanceIsPlainNumbersInTheirStatedOrder() {
        const string Text = """{"colors":[0.5,0.125,0.0625,1],"octaves":[0.25,0.125,0.75,-0.5,0.5,0.25,-0.25,0.0625,-0.0625,0.875],"finest":0.03125,"width":1.5}""";

        Appearance read = JsonSerializer.Deserialize<Appearance>(Text)!;

        Assert.Equal(new Vector3(0.5f, 0.125f, 0.0625f), Assert.Single(read.Palette.Colors).Oklab);
        Assert.Equal(Some(1.5d), read.Width.Map(static width => (double)width.Meters));
        Assert.Equal(Some((0.03125f, 0.25f, 0.875f)), read.Texture.Map(static texture => (texture.Finest, texture.Octaves[0].contrast, texture.Octaves[0].regularity)));
        Assert.Equal(Text, JsonSerializer.Serialize(read));
    }
}
