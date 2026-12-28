using System.Drawing;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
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

    private static float Drawn(int x, int y, int seed) {
        uint word = Mixed(Mixed(Mixed((uint)seed) + (uint)x) + (uint)y);
        return (word >> 8) * 0x1p - 24f;

        static uint Mixed(uint held) => unchecked(((held ^ (held >> 16)) * 0x21F0AAADu) switch { var once => ((once ^ (once >> 15)) * 0x735A2D97u) switch { var twice => twice ^ (twice >> 15) } });
    }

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

    [Fact]
    public void AColorSearchLeavesTextureOutAndASearchWithoutWeightsComparesNothing() {
        Appearance wall = Measured(Wall(width: 1.5f, seed: 1), 1.5d);
        Appearance red = Appearance.Of(Palette.Of(new Unicolour(ColourSpace.RgbLinear, 0.32d, 0.12d, 0.08d)));

        AppearanceDifference found = AppearanceSearch.Default.Difference(red, wall);

        Assert.True(found.Texture.IsNone);
        Assert.Equal(found.Color.Distance, found.Distance);
        Assert.Equal(float.PositiveInfinity, (AppearanceSearch.Default with { Color = 0f }).Difference(red, wall).Distance);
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
        Appearance brick = Appearance.Of(Palette.Of(s_black));
        Appearance wall = Appearance.Of(Palette.Of([(s_black, 3d), (s_white, 1d)]).ThrowIfFail());
        AppearanceSearch exact = AppearanceSearch.Default with { Stops = 0f, Tint = 0f };

        Assert.True(exact.Difference(brick, wall).Color.Distance > 0f);
        Assert.Equal(0f, (exact with { Unmatched = 0.25f }).Difference(brick, wall).Color.Distance, 1e-4f);
    }

    [Fact]
    public void HalfTheLightReadsAsAboutOneStopAndNotAsAnotherColor() {
        (Appearance dim, Appearance lit) = (Measured(Wall(width: 1.5f, seed: 1, light: 0.5f)), Measured(Wall(width: 1.5f, seed: 1)));

        ColorDifference found = AppearanceSearch.Default.Difference(dim, lit).Color;

        Assert.InRange(found.Stops, 0.75f, 1.05f);
        Assert.True(found.Distance < (AppearanceSearch.Default with { Stops = 0f, Tint = 0f }).Difference(dim, lit).Color.Distance);
    }

    [Fact]
    public void AMixWithoutOneColorKeepsTheProportionsOfTheRest() {
        Palette mix = Palette.Of([(s_black, 10d), (new Unicolour("#8A3B2A"), 60d), (s_white, 30d)]).ThrowIfFail();

        Assert.Equal([2f / 3f, 1f / 3f], mix.Without(mix.Colors[2]).ThrowIfFail().Colors.Map(static color => color.Share));
        _ = Expect.FailedReason(Palette.Of(s_black).Without(Palette.Of(s_black).Colors[0]), ImagingReason.Degenerate);
        _ = Expect.FailedReason(Palette.Of([(s_black, 0d)]), ImagingReason.Range);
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
    public void AStoredAppearanceReadsBackEqualToTheOneMeasured() {
        Appearance wall = Measured(Wall(width: 1.5f, seed: 1), 1.2d);

        Assert.Equal(wall, JsonSerializer.Deserialize<Appearance>(JsonSerializer.Serialize(wall)));
    }

    [Fact]
    public void AStoredAppearanceIsPlainNumbers()
        => Assert.Equal(
            Appearance.Of(Palette.Of(new Unicolour(ColourSpace.Oklab, 0.5d, 0.125d, 0.0625d))) with { Width = Some(UnitsNet.Length.FromMeters(1.2d)) },
            JsonSerializer.Deserialize<Appearance>("""{"colors":[0.5,0.125,0.0625,1],"octaves":[],"finest":0,"width":1.2}"""));
}
