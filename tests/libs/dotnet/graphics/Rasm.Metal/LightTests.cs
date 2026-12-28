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

    [Fact]
    public void AStillSkyKeepsTheSameSparseStarsWhenSceneTimeAdvances() {
        PixelExtent extent = PixelExtent.Validated(640, 360).ThrowIfFail();
        Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        Effect stars = EffectSamples.Entry(Starfield.Default with { SkyExposure = 0f }) with { Where = Coverage.Whole };
        EffectChain chain = EffectChain.Validated([stars]).ThrowIfFail();
        Vector4[] Sky(int seconds) {
            EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Time = Some(NodaTime.Duration.FromSeconds(seconds)) };
            Picture image = chain.Graph(dark, context, EffectFiles.Create()).Run().Root;
            return [.. TestHost.Renderer.Rendered(image, extent).Run().View.Span];
        }

        Vector4[] sky = Sky(0);

        Assert.Contains(sky, static pixel => pixel != Vector4.UnitW);
        Assert.Contains(sky, static pixel => pixel == Vector4.UnitW);
        Expect.Close(sky, Sky(1), 1e-6f);
    }

    [Fact]
    public void ThinningASkyRemovesStarsWithoutDimmingTheSurvivors() {
        PixelExtent extent = PixelExtent.Validated(384, 256).ThrowIfFail();
        Picture black = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        Vector4[] Sky(float density) {
            Starfield field = Starfield.Default with {
                SkyExposure = 0f,
                Stars = new Scatter(ShortSideLength.Create(1f / 16f), ShortSideLength.Create(1f / 128f)) { Density = density },
                Halo = 0f,
            };
            EffectChain chain = EffectChain.Validated([EffectSamples.Entry(field) with { Where = Coverage.Whole }]).ThrowIfFail();
            Picture root = chain.Graph(black, context, EffectFiles.Create()).Run().Root;
            return [.. TestHost.Renderer.Rendered(root, extent).Run().View.Span];
        }

        Vector4[] full = Sky(1f);
        Vector4[] sparse = Sky(0.25f);

        Assert.Contains(sparse, static pixel => pixel.Y > 0f);
        Assert.Contains(sparse.Zip(full), static pair => pair.First.Y is 0f && pair.Second.Y > 0f);
        Assert.All(sparse, (pixel, i) => Assert.InRange(pixel.Y, 0f, full[i].Y + 1e-6f));
        Assert.Contains(sparse.Zip(full), static pair => pair.First.Y > 0f && pair.First.Y == pair.Second.Y);
    }

    [Fact]
    public void DoublingResolutionKeepsTheSameConstellationInFrameCoordinates() {
        Starfield sky = Starfield.Default with {
            SkyExposure = 0f,
            Stars = new Scatter(ShortSideLength.Create(0.1f), ShortSideLength.Create(0.015625f)) { Density = 0.5f },
            Halo = 0f,
        };
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(sky) with { Where = Coverage.Whole }]).ThrowIfFail();
        PixelFrame Render(int scale) {
            PixelExtent extent = PixelExtent.Validated(256 * scale, 128 * scale).ThrowIfFail();
            Picture black = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.UnitW), extent);
            EffectGraph graph = chain.Graph(black, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();
            return TestHost.Renderer.Rendered(graph.Root, extent).Run();
        }

        PixelFrame small = Render(1);
        PixelFrame large = Render(2);
        Vector4[] averaged = PixelSamples.Create(small.Size.Width, small.Size.Height, p =>
            (large.View.Span[2 * p.Y, 2 * p.X] + large.View.Span[2 * p.Y, 2 * p.X + 1]
            + large.View.Span[2 * p.Y + 1, 2 * p.X] + large.View.Span[2 * p.Y + 1, 2 * p.X + 1]) / 4f);
        Vector4[] reference = [.. small.View.Span];
        double energy = reference.Sum(static pixel => (double)pixel.Y);

        Assert.True(energy > 0d);
        Assert.InRange(reference.Zip(averaged, static (a, b) => double.Abs(a.Y - b.Y)).Sum() / energy, 0d, 0.15d);
    }

    [Fact]
    public void APanoramaHoldsTheSunWhereMaterialsLookForItAndDimsUnderACloudDeck() {
        PixelExtent extent = PixelExtent.Validated(256, 128).ThrowIfFail();
        Vector3 sun = Vector3.Normalize(new Vector3(0.3f, 0.8f, 0.5f));
        Sky clear = Sky.Default with { Lights = [new SkyLight(sun)] };
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        Vector4[] Light(Sky sky) => [.. TestHost.Renderer.Rendered(sky.Panorama(context).ThrowIfFail(), extent).Run().View.Span];
        double Upward(Vector4[] light) => light.Take(extent.Width * extent.Height / 2)
            .Select((pixel, at) => (double)pixel.Y * double.CosPi(0.5d - (at / extent.Width + 0.5d) / extent.Height)).Sum();

        Vector4[] open = Light(clear);
        (int row, int column) = int.DivRem(Enumerable.Range(0, open.Length).MaxBy(at => open[at].Y), extent.Width);

        Assert.InRange(column + 0.5d, extent.Width * (0.5d - double.Atan2Pi(sun.Y, sun.X) / 2d) - 1d, extent.Width * (0.5d - double.Atan2Pi(sun.Y, sun.X) / 2d) + 1d);
        Assert.InRange(row + 0.5d, extent.Height * (0.5d - double.AsinPi(sun.Z)) - 1d, extent.Height * (0.5d - double.AsinPi(sun.Z)) + 1d);
        Assert.True(Upward(Light(clear with { Clouds = Sky.Overcast.Clouds })) < Upward(open));
    }

    // --- [EMISSION]

    [Fact]
    public void EmittedLightIsIndependentOfBackdropAlphaAndNeverAddsCoverage() {
        PixelExtent extent = PixelExtent.Validated(128, 96).ThrowIfFail();
        Effect stars = EffectSamples.Entry(Starfield.Default with { SkyExposure = 0f }) with { Where = Coverage.Whole };
        EffectChain chain = EffectChain.Validated([stars]).ThrowIfFail();
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        Vector4[] Render(float alpha) {
            Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => Vector4.UnitW * alpha), extent);
            Picture root = chain.Graph(dark, context, EffectFiles.Create()).Run().Root;
            return [.. TestHost.Renderer.Rendered(root, extent).Run().View.Span];
        }

        Vector4[] opaque = Render(1f);
        Vector4[] transparent = Render(0f);

        Assert.Contains(opaque, static pixel => pixel.X > 0f);
        Assert.All(opaque, static pixel => Assert.Equal(1f, pixel.W));
        Expect.Close(opaque.Select(static pixel => pixel with { W = 0f }).ToArray(), transparent, 1e-6f);
    }

    [Theory]
    [InlineData(64, 32)]
    [InlineData(65, 33)]
    public void BloomVariesWithinAnOctaveAndCannotCrossItsDestinationMask(int width, int height) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        int split = width / 2;
        Picture lamp = TextureSamples.Pass(PixelSamples.Create(width, height, p =>
            p.X == split - 1 && p.Y == height / 2 ? new Vector4(8f, 4f, 2f, 0.0625f) : Vector4.UnitW), extent);
        Picture matte = TextureSamples.Pass(PixelSamples.Create(width, height, p => p.X < split ? Vector4.One : Vector4.UnitW), extent);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Subject = Some(matte) };
        Coverage left = new CoverageSource.Subject();
        Effect Spill(double radius) => EffectSamples.Entry(Bloom.Default with {
            Strength = 1f,
            Threshold = Some(4f),
            From = left,
            Size = ShortSideLength.Of(radius, extent).ThrowIfFail(),
        });
        Vector4[] BehindMask(Effect effect) {
            EffectGraph graph = EffectChain.Validated([effect]).ThrowIfFail().Graph(lamp, context, EffectFiles.Create()).Run();
            PixelFrame picture = TestHost.Renderer.Rendered(graph.Root, extent).Run();
            return [.. picture.View.Span.Slice(0, split, height, width - split)];
        }

        Vector4[] narrow = BehindMask(Spill(10d));
        Vector4[] wide = BehindMask(Spill(14d));
        Assert.Contains(narrow, static pixel => pixel.X > 0f);
        Assert.Contains(wide.Zip(narrow), static pair => float.Abs(pair.First.X - pair.Second.X) > 0.001f);
        Assert.All(BehindMask(Spill(14d) with { Where = left }), static pixel => Assert.Equal(Vector4.UnitW, pixel));
    }

    [Fact]
    public void AFlareOverAPlaceOfThePictureGlowsThereWithoutTheDepthOfTheScene() {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        LensFlare glow = LensFlare.Default with { Source = new FlareSource.Point(new Vector2(0.25f, 0.75f)), Starburst = None, Bar = None, Ring = None, Ghosts = None };
        EffectChain chain = EffectSamples.Chain(glow);
        Picture dark = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, Vector4.UnitW), extent);

        EffectGraph graph = chain.Graph(dark, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();
        Vector4[] light = [.. TestHost.Renderer.Rendered(graph.Root, extent).Run().View.Span];
        (int row, int column) = int.DivRem(Enumerable.Range(0, light.Length).MaxBy(at => light[at].Y), extent.Width);

        Assert.True(glow.Source.Occlusion);
        Assert.Empty(chain.Needs.Guides);
        Expect.Close(new Vector2(80f, 135f), new Vector2(column + 0.5f, row + 0.5f), 0.8d);
    }

    // --- [ATMOSPHERE]

    [Theory]
    [InlineData(320, 240)]
    [InlineData(640, 480)]
    public void HeatHazeBendsAStraightHorizonWithoutDoublingItOrPullingBlackIntoTheFrame(int width, int height) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(width, height, p => new Vector4(new Vector3(p.Y < height / 2 ? 0.25f : 0.75f), 1f));
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(Turbulence.Default)]).ThrowIfFail();
        Picture root = chain.Graph(TextureSamples.Pass(source, extent), context, EffectFiles.Create()).Run().Root;
        PixelFrame image = TestHost.Renderer.Rendered(root, extent).Run();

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
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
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
    public void APointBlursByItsDistanceFromTheFocusAndByTheShareOfItsPlace() {
        PixelExtent extent = PixelExtent.Validated(240, 100).ThrowIfFail();
        Projection.Rectilinear lens = new(extent, ViewWindow.Centered(1f, extent).ThrowIfFail());
        LensFocus focus = new LensFocus { FocalLength = UnitsNet.Length.FromMillimeters(50), Distance = UnitsNet.Length.FromMillimeters(550), FNumber = 0.5f }.On(lens);
        Picture points = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => p is { X: 40 or 120 or 200, Y: 50 } ? new Vector4(100f) : Vector4.UnitW), extent);
        Picture distances = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X switch { < 80 => 1.1f, < 160 => 0.55f, _ => 1.1f })), extent);
        Picture share = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X < 160 ? 0.5f : 1f)), extent);
        ImageFilter.Defocused blur = new(LensPupil.Round, 30d) { Depth = Some(distances), Lens = Some((focus, (Projection)lens)), Share = Some(share) };

        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Filtered(points, blur), extent).Run();
        double far = 100d * (0.5d * 0.05d * 0.05d / (0.5d * (0.55d - 0.05d)) * (1.1d - 0.55d) / 1.1d) / (0.05d * lens.Window.Size.Y);

        Assert.Equal(0.5d * far, Radius(40), 0.05d * far);
        Assert.Equal(0d, Radius(120), 0.1d);
        Assert.Equal(far, Radius(200), 0.05d * far);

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

    [Theory]
    [InlineData(2f, 50, 80, 24, 50)]
    [InlineData(0.5f, 12, 40, 24, 50)]
    public void FieldCurvatureKeepsAnAreaSharpAsWideAsItsAspectSays(float aspect, int sharpAcross, int blurredAcross, int sharpDown, int blurredDown) {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        (int X, int Y)[] points = [(160 + sharpAcross, 90), (160, 90 + sharpDown), (160 + blurredAcross, 90), (160, 90 + blurredDown)];
        Picture stars = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, p => points.Contains((p.X, p.Y)) ? Vector4.One : Vector4.UnitW), extent);
        Defocus lens = new Defocus.Curvature(aspect) { Radius = ShortSideLength.Create(0.1f), Extent = ShortSideLength.Create(0.15f), Feather = ShortSideLength.Create(0.25f) };

        EffectGraph graph = EffectSamples.Chain(lens).Graph(stars, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), EffectFiles.Create()).Run();
        PixelFrame image = TestHost.Renderer.Rendered(graph.Root, extent).Run();
        float[] light = [.. points.Select(point => image.View.Span[point.Y, point.X].Y)];

        Assert.All(light[..2], static value => Assert.InRange(value, 0.9f, 1f));
        Assert.All(light[2..], static value => Assert.InRange(value, 0f, 0.2f));
    }

    // --- [SIGNALS]

    [Fact]
    public void GrainPreservesMeanLightAndNoiseStaysAnchoredInADetail() {
        PixelExtent extent = PixelExtent.Validated(512, 256).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, p =>
            new Vector4(new Vector3(p.X < extent.Width / 2 ? 0.0625f : 1f), 1f));
        Effect grain = EffectSamples.Entry(FilmGrain.Default);
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        static PixelFrame Render(EffectChain chain, Picture input, EffectContext view) {
            EffectGraph graph = chain.Graph(input, view, EffectFiles.Create()).Run();
            return TestHost.Renderer.Rendered(graph.Root, view.Extent).Run();
        }

        Picture full = TextureSamples.Pass(source, extent);
        PixelFrame frame = Render(EffectChain.Validated([grain]).ThrowIfFail(), full, context);
        Vector4[] image = [.. frame.View.Span];
        double[] residuals = [.. image.Zip(source, static (sample, reference) => (double)sample.Y / reference.Y - 1d)];
        double[] shadows = [.. residuals.Where(static (_, i) => i % 512 < 256)];
        double[] highlights = [.. residuals.Where(static (_, i) => i % 512 >= 256)];

        Assert.InRange(double.Abs(shadows.Average()), 0d, 0.01d);
        Assert.InRange(double.Abs(highlights.Average()), 0d, 0.01d);
        double highlightPower = highlights.Average(static error => error * error);
        Assert.True(highlightPower > 0d);
        Assert.True(shadows.Average(static error => error * error) > highlightPower);

        Point origin = new(247, 27);
        PixelExtent detail = PixelExtent.Validated(23, 17).ThrowIfFail();
        int At(int x, int y) => (y + origin.Y) * extent.Width + x + origin.X;
        Picture cropped = TextureSamples.Pass(PixelSamples.Create(detail.Width, detail.Height, pixel => source[At(pixel.X, pixel.Y)]), detail);
        Effect sensor = EffectSamples.Entry(SensorCapture.Default);
        EffectChain chain = EffectChain.Validated([grain, sensor]).ThrowIfFail();
        Vector4[] sheet = [.. Render(chain, full, context).View.Span];
        Vector4[] patch = [.. Render(chain, cropped, context with { Extent = detail, Window = Some((extent, origin)) }).View.Span];
        const int reach = 2;
        Vector4[] Inside(Func<int, int, Vector4> at) => PixelSamples.Create(detail.Width - 2 * reach, detail.Height - 2 * reach, pixel => at(pixel.X + reach, pixel.Y + reach));
        Expect.Close(Inside((x, y) => sheet[At(x, y)]), Inside((x, y) => patch[y * detail.Width + x]), 1e-6f);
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
        Effect<Glitch> effect = EffectSamples.Entry(broken);
        EffectGraph graph = EffectChain.Validated([effect]).ThrowIfFail().Graph(TextureSamples.Pass(input, extent), context, EffectFiles.Create()).Run();
        PixelFrame frame = TestHost.Renderer.Rendered(graph.Root, extent).Run();
        Vector4[] pixels = [.. frame.View.Span];

        Assert.All(Enumerable.Range(0, pixels.Length).Where(static index => index % 64 < 20),
            index => Assert.InRange(Vector4.Distance(pixels[index], input[index]), 0f, 0.0002f));
        Assert.Contains(Enumerable.Range(0, pixels.Length), index => index % 64 >= 44 && Vector4.Distance(pixels[index], input[index]) > 0.01f);
    }
}
