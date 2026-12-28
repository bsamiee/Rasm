using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LightTests {

    // --- [SKIES]

    private static readonly Scatter s_scattered = new(ShortSideLength.Create(1f / 16f), ShortSideLength.Create(1f / 128f));

    private static PixelFrame Starred(Starfield field, PixelExtent extent, float alpha = 1f, int seconds = 0) {
        Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, Vector4.UnitW * alpha), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Time = Some(NodaTime.Duration.FromSeconds(seconds)) };
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(field with { SkyExposure = 0f }) with { Where = Coverage.Whole }]).ThrowIfFail();
        return TestHost.Renderer.Rendered(chain.Graph(dark, context, EffectFiles.Create()).Run().Root, extent).Run();
    }

    [Fact]
    public void AStillSkyKeepsTheSameSparseStarsWhenSceneTimeAdvances() {
        PixelExtent extent = PixelExtent.Validated(640, 360).ThrowIfFail();

        Vector4[] sky = [.. Starred(Starfield.Default, extent).View.Span];

        Assert.Contains(sky, static pixel => pixel != Vector4.UnitW);
        Assert.Contains(sky, static pixel => pixel == Vector4.UnitW);
        Expect.Close(sky, [.. Starred(Starfield.Default, extent, seconds: 1).View.Span], 1e-6f);
    }

    [Fact]
    public void ThinningASkyRemovesStarsWithoutDimmingTheSurvivors() {
        PixelExtent extent = PixelExtent.Validated(384, 256).ThrowIfFail();
        Vector4[] Sky(float density) => [.. Starred(Starfield.Default with { Stars = s_scattered with { Density = density }, Halo = 0f }, extent).View.Span];

        Vector4[] full = Sky(1f);
        Vector4[] sparse = Sky(0.25f);

        Assert.Contains(sparse, static pixel => pixel.Y > 0f);
        Assert.Contains(sparse.Zip(full), static pair => pair.First.Y is 0f && pair.Second.Y > 0f);
        Assert.All(sparse, (pixel, i) => Assert.InRange(pixel.Y, 0f, full[i].Y + 1e-6f));
        Assert.Contains(sparse.Zip(full), static pair => pair.First.Y > 0f && pair.First.Y == pair.Second.Y);
    }

    [Fact]
    public void DoublingResolutionKeepsTheSameConstellationInFrameCoordinates() {
        Starfield sky = Starfield.Default with { Stars = new Scatter(ShortSideLength.Create(0.1f), ShortSideLength.Create(0.015625f)) { Density = 0.5f }, Halo = 0f };

        PixelFrame small = Starred(sky, PixelExtent.Validated(256, 128).ThrowIfFail());
        PixelFrame large = Starred(sky, PixelExtent.Validated(512, 256).ThrowIfFail());
        Vector4[] averaged = PixelSamples.Create(small.Size.Width, small.Size.Height, p =>
            (large.View.Span[2 * p.Y, 2 * p.X] + large.View.Span[2 * p.Y, 2 * p.X + 1]
            + large.View.Span[2 * p.Y + 1, 2 * p.X] + large.View.Span[2 * p.Y + 1, 2 * p.X + 1]) / 4f);
        Vector4[] reference = [.. small.View.Span];
        double energy = reference.Sum(static pixel => (double)pixel.Y);

        Assert.True(energy > 0d);
        Assert.InRange(reference.Zip(averaged, static (a, b) => double.Abs(a.Y - b.Y)).Sum() / energy, 0d, 0.15d);
    }

    // --- [EMISSION]

    [Fact]
    public void EmittedLightIsIndependentOfBackdropAlphaAndNeverAddsCoverage() {
        PixelExtent extent = PixelExtent.Validated(128, 96).ThrowIfFail();

        Vector4[] opaque = [.. Starred(Starfield.Default, extent).View.Span];
        Vector4[] transparent = [.. Starred(Starfield.Default, extent, alpha: 0f).View.Span];

        Assert.Contains(opaque, static pixel => pixel.X > 0f);
        Assert.All(opaque, static pixel => Assert.Equal(1f, pixel.W));
        Expect.Close(opaque.Select(static pixel => pixel with { W = 0f }).ToArray(), transparent, 1e-6f);
    }

    [Fact]
    public void BloomCannotCrossTheMaskOfItsPicture() {
        const int Split = 32;
        PixelExtent extent = PixelExtent.Validated(2 * Split, 32).ThrowIfFail();
        Picture lamp = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: Split - 1, Y: 16 } ? new Vector4(8f, 4f, 2f, 0.0625f) : Vector4.UnitW), extent);
        Picture matte = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => p.X < Split ? Vector4.One : Vector4.UnitW), extent);
        Effect bloom = EffectSamples.Entry(GlareScene.Bloom with {
            Glare = GlareScene.Bloom.Glare with { Threshold = 16f },
            Causes = [new GlareCause { Kind = new GlareHalo { Share = Vector3.One, Reach = new Vector3(14f / extent.ShortSide) } }],
            From = new CoverageSource.Subject(),
        });

        Assert.Contains(BehindMask(bloom), static pixel => pixel.X > 0f);
        Assert.All(BehindMask(bloom with { Where = new CoverageSource.Subject() }), static pixel => Assert.Equal(Vector4.UnitW, pixel));

        Vector4[] BehindMask(Effect effect) {
            EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };
            EffectGraph graph = EffectChain.Validated([effect]).ThrowIfFail().Graph(lamp, context, EffectFiles.Create()).Run();
            return [.. TestHost.Renderer.Rendered(graph.Root, extent).Run().View.Span.Slice(0, Split, extent.Height, Split)];
        }
    }

    [Fact]
    public void AFlareOverAPlaceOfThePictureGlowsThereWithoutTheDepthOfTheScene() {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        FlareScene glow = new() { Lamps = [new FlareSource(new LampPlace.Seen(new Vector2(0.25f, 0.75f)))], Elements = [FlareElement.Glow] };
        EffectChain chain = EffectSamples.Chain(glow);
        Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, Vector4.UnitW), extent);

        EffectGraph graph = chain.Graph(dark, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();
        Vector4[] light = [.. TestHost.Renderer.Rendered(graph.Root, extent).Run().View.Span];
        (int row, int column) = int.DivRem(Enumerable.Range(0, light.Length).MaxBy(at => light[at].Y), extent.Width);

        Assert.Empty(chain.Needs.Guides);
        Expect.Close(new Vector2(80f, 135f), new Vector2(column + 0.5f, row + 0.5f), 0.8d);
    }

    // --- [ATMOSPHERE]

    [Theory]
    [InlineData(320, 240)]
    [InlineData(640, 480)]
    public void HeatHazeBendsAStraightHorizonWithoutDoublingItOrPullingBlackIntoTheFrame(int width, int height) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Picture halves = TextureSamples.Pass(PixelSamples.Create(width, height, p => new Vector4(new Vector3(p.Y < height / 2 ? 0.25f : 0.75f), 1f)), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        EffectGraph graph = EffectChain.Validated([EffectSamples.Entry(Turbulence.Default)]).ThrowIfFail().Graph(halves, context, EffectFiles.Create()).Run();
        PixelFrame image = TestHost.Renderer.Rendered(graph.Root, extent).Run();

        int[] horizon = [.. Enumerable.Range(0, width).Select(x => {
            Assert.Equal(0.25f, image.View.Span[0, x].X, 0.001f);
            Assert.Equal(0.75f, image.View.Span[height - 1, x].X, 0.001f);
            return Assert.Single(Enumerable.Range(1, height - 1), y => image.View.Span[y - 1, x].X < 0.5f && image.View.Span[y, x].X >= 0.5f);
        })];
        Assert.True(horizon.Max() > horizon.Min());
    }

    [Fact]
    public async Task EachAdditionalHalfDistanceHalvesOnlyTheLightAboveTheFogColorAfterExposure() {
        PixelExtent extent = PixelExtent.Validated(6, 1).ThrowIfFail();
        Picture depth = Picture.Table([new(1f), new(2f), new(5f), new(8f), new(8f), new(8f)]).ThrowIfFail();
        Picture density = Picture.Table([Vector4.One, Vector4.One, Vector4.One, Vector4.One, new(0.5f, 0.5f, 0.5f, 1f), Vector4.UnitW]).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(6, 1, static _ => new Vector4(new Vector3(0.5f), 1f)), extent);
        Camera camera = new(Matrix4x4.Identity, new LensProjection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) {
            Camera = Some(camera),
            Subject = Some(density),
            Guides = HashMap((PlaneRole.Depth, depth)),
        };
        Fog.Depth fog = new() {
            Start = UnitsNet.Length.FromMeters(2),
            Visibility = UnitsNet.Length.FromMeters(3d * double.Log(20d)),
            Density = new Varying<float>(float.Log(2f)) { Follows = Some<Coverage>(new CoverageSource.Subject()) },
            Colors = Ramps.Solid(new Unicolour(ColourSpace.RgbLinear, 0.25d)),
        };
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new SceneExposure(1f)),
            EffectSamples.Entry<Fog>(fog),
        ]).ThrowIfFail();
        CancellationToken token = TestContext.Current.CancellationToken;
        EffectGraph graph = await chain.Graph(source, context, EffectFiles.Create()).RunAsync(token);
        PixelFrame frame = await TestHost.Renderer.Rendered(graph.Root, extent).RunAsync(token);

        float[] light = [1f, 1f, 0.625f, 0.4375f, 0.625f, 1f];
        Expect.Close(light.Select(static value => new Vector4(new Vector3(value), 1f)).ToArray(), frame.View.Span.GetRowSpan(0), 0.002f);
    }

    // --- [FOCUS]

    [Fact]
    public void APointBlursByItsDistanceOnEitherSideOfTheFocusAndByTheShareOfItsPlace() {
        const double FocalLength = 0.05d;
        const double Focus = 0.55d;
        PixelExtent extent = PixelExtent.Validated(320, 100).ThrowIfFail();
        LensProjection.Rectilinear lens = new(extent, ViewWindow.Centered(1f, extent).ThrowIfFail());
        LensFocus focus = new LensFocus { FocalLength = UnitsNet.Length.FromMeters(FocalLength), Distance = UnitsNet.Length.FromMeters(Focus), FNumber = 1f }.On(lens);
        Picture points = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: 40 or 120 or 200 or 280, Y: 50 } ? new Vector4(100f) : Vector4.UnitW), extent);
        Picture distances = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p =>
            new Vector4(p.X switch { < 80 => 1.1f, < 160 => 0.55f, < 240 => 1.1f, _ => 0.275f })), extent);
        Picture share = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X < 160 ? 0.5f : 1f)), extent);
        ImageFilter.Defocused blur = new(LensPupil.Round, 30d) { Depth = Some(distances), Lens = Some((focus, (LensProjection)lens)), Share = Some(share) };

        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Filtered(points, blur), extent).Run();

        double tolerance = 0.05d * Blurred(1.1d);
        Assert.Equal(0.5d * Blurred(1.1d), Radius(40), tolerance);
        Assert.Equal(0d, Radius(120), 0.1d);
        Assert.Equal(Blurred(1.1d), Radius(200), tolerance);
        Assert.Equal(Blurred(0.275d), Radius(280), 2d * tolerance);

        double Blurred(double distance)
            => extent.Height * (FocalLength / 2d * FocalLength / (Focus - FocalLength) * double.Abs(distance - Focus) / distance) / (FocalLength * lens.Window.Size.Y);

        double Radius(int center) {
            (double light, double moment) = Enumerable.Range(0, extent.Height).SelectMany(y => Enumerable.Range(center - 39, 79).Select(x => (X: x, Y: y)))
                .Aggregate((Light: 0d, Moment: 0d), (held, at) => {
                    double texel = image.View.Span[at.Y, at.X].Y;
                    return (held.Light + texel, held.Moment + texel * (double.Pow(at.X - center, 2d) + double.Pow(at.Y - 50, 2d)));
                });
            return double.Sqrt(2d * moment / light);
        }
    }

    [Fact]
    public void LocalAxialBlurConservesEachColorSpreadsBlueFarthestAndLeavesGreenAndAlphaInFocus() {
        PixelExtent extent = PixelExtent.Validated(96, 32).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static p => p.X is 16 or 80 ? Vector4.One : Vector4.UnitW);
        Picture subject = Picture.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(subject) };
        AxialAberration lens = new() {
            Aperture = Iris.Round with { Blades = 16 },
            Radius = new Varying<ShortSideLength>(ShortSideLength.Of(8d, extent).ThrowIfFail()) { Follows = Some<Coverage>(new CoverageSource.Subject()) },
        };
        Effect<AxialAberration> effect = EffectSamples.Entry(lens);
        EffectGraph graph = EffectChain.Validated([effect]).ThrowIfFail().Graph(TextureSamples.Pass(source, extent), context, EffectFiles.Create()).Run();
        PixelFrame image = TestHost.Renderer.Rendered(graph.Root, extent).Run();
        Vector4[] row = image.View.Span.GetRowSpan(16).ToArray();

        Assert.Equal(Vector4.One, row[16]);
        Assert.All(row, (pixel, i) => {
            Assert.Equal(source[i].Y, pixel.Y, 1e-5f);
            Assert.Equal(1f, pixel.W, 1e-5f);
        });
        Assert.Equal(2f, row.Sum(static pixel => pixel.X), 0.02f);
        Assert.Equal(2f, row.Sum(static pixel => pixel.Z), 0.02f);
        Assert.All(row[85..], static pixel => Assert.Equal(0f, pixel.X, 1e-5f));
        Assert.Contains(row[85..], static pixel => pixel.Z > 0f);
    }

    [Fact]
    public void FieldCurvatureKeepsAnAreaSharpAsWideAsItsAspectSays() {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        (int X, int Y)[] points = [(210, 90), (160, 114), (240, 90), (160, 140)];
        Picture stars = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, p => points.Contains((p.X, p.Y)) ? Vector4.One : Vector4.UnitW), extent);
        Defocus lens = new Defocus.Curvature(2f) { Radius = ShortSideLength.Create(0.1f), Extent = ShortSideLength.Create(0.15f), Feather = ShortSideLength.Create(0.25f) };

        EffectGraph graph = EffectSamples.Chain(lens).Graph(stars, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();
        PixelFrame image = TestHost.Renderer.Rendered(graph.Root, extent).Run();
        float[] light = [.. points.Select(point => image.View.Span[point.Y, point.X].Y)];

        Assert.All(light[..2], static value => Assert.InRange(value, 0.9f, 1f));
        Assert.All(light[2..], static value => Assert.InRange(value, 0f, 0.2f));
    }

    // --- [SIGNALS]

    [Fact]
    public void GrainPreservesMeanLightAndNoiseStaysAnchoredInADetail() {
        const int Reach = 2;
        PixelExtent extent = PixelExtent.Validated(512, 256).ThrowIfFail();
        PixelExtent detail = PixelExtent.Validated(23, 17).ThrowIfFail();
        Point origin = new(247, 27);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        Effect grain = EffectSamples.Entry(FilmGrain.Default);
        EffectChain noisy = EffectChain.Validated([grain, EffectSamples.Entry(SensorCapture.Default)]).ThrowIfFail();

        Vector4[] grained = [.. Drawn(EffectChain.Validated([grain]).ThrowIfFail(), context, Point.Empty).View.Span];
        PixelFrame sheet = Drawn(noisy, context, Point.Empty);
        PixelFrame patch = Drawn(noisy, context with { Extent = detail, Window = Some((extent, origin)) }, origin);

        double[] shadows = [.. grained.Where(static (_, i) => i % 512 < 256).Select(static pixel => pixel.Y / 0.0625d - 1d)];
        double[] highlights = [.. grained.Where(static (_, i) => i % 512 >= 256).Select(static pixel => pixel.Y - 1d)];
        Assert.Equal(0d, shadows.Average(), 0.01d);
        Assert.Equal(0d, highlights.Average(), 0.01d);
        double highlightPower = highlights.Average(static error => error * error);
        Assert.True(highlightPower > 0d);
        Assert.True(shadows.Average(static error => error * error) > highlightPower);
        Expect.Close([.. sheet.View.Span.Slice(origin.Y + Reach, origin.X + Reach, detail.Height - 2 * Reach, detail.Width - 2 * Reach)],
            [.. patch.View.Span.Slice(Reach, Reach, detail.Height - 2 * Reach, detail.Width - 2 * Reach)], 1e-6f);

        static PixelFrame Drawn(EffectChain chain, EffectContext view, Point corner) {
            Picture steps = TextureSamples.Pass(PixelSamples.Create(view.Extent.Width, view.Extent.Height, p => new Vector4(new Vector3(p.X + corner.X < 256 ? 0.0625f : 1f), 1f)), view.Extent);
            return TestHost.Renderer.Rendered(chain.Graph(steps, view, EffectFiles.Create()).Run().Root, view.Extent).Run();
        }
    }

    [Theory]
    [InlineData(0.25f, 0f)]
    [InlineData(null, 1f)]
    public void BlockDisplacementAndSignalDamageEachRespectTheUndisturbedHalfOfAMatte(float? blockShift, float lumaCorruption) {
        PixelExtent extent = PixelExtent.Validated(64, 32).ThrowIfFail();
        Vector4[] input = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4((p.X + 1) / 65f, 0.375f, 0.25f, 1f));
        Picture subject = Picture.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(subject) };
        Glitch broken = Glitch.Default with {
            BlockShift = Optional(blockShift).Traverse(shift => ShortSideLength.Of(shift * extent.ShortSide, extent)).As().ThrowIfFail(),
            LumaCorruption = lumaCorruption,
            Blocks = new Scatter(ShortSideLength.Create(0.125f), ShortSideLength.Create(0.0625f)) {
                Density = new Varying<float>(1f) { Follows = Some<Coverage>(new CoverageSource.Subject()) },
                Evenness = 1f,
            },
        };

        EffectGraph graph = EffectChain.Validated([EffectSamples.Entry(broken)]).ThrowIfFail().Graph(TextureSamples.Pass(input, extent), context, EffectFiles.Create()).Run();
        Vector4[] pixels = [.. TestHost.Renderer.Rendered(graph.Root, extent).Run().View.Span];

        Assert.All(Enumerable.Range(0, pixels.Length).Where(static index => index % 64 < 20),
            index => Assert.InRange(Vector4.Distance(pixels[index], input[index]), 0f, 0.0002f));
        Assert.Contains(Enumerable.Range(0, pixels.Length), index => index % 64 >= 44 && Vector4.Distance(pixels[index], input[index]) > 0.01f);
    }
}
