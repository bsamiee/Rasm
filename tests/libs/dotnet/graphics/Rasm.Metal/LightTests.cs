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
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LightTests {

    // --- [SKIES]

    [Fact]
    public void APanoramaHoldsTheSunWhereMaterialsLookForIt() {
        PixelExtent extent = PixelExtent.Validated(256, 128).ThrowIfFail();
        Vector3 sun = Vector3.Normalize(new Vector3(0.3f, 0.8f, 0.5f));
        Picture panorama = (Sky.Default with { Lights = [new SkyLight(sun)] }).Panorama(new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb)).ThrowIfFail();

        Vector4[] light = [.. TestHost.Renderer.Rendered(panorama, extent).Run().View.Span];
        (int row, int column) = int.DivRem(Enumerable.Range(0, light.Length).MaxBy(at => light[at].Y), extent.Width);

        Assert.Equal(extent.Width * (0.5d - double.Atan2Pi(sun.Y, sun.X) / 2d), column + 0.5d, 1d);
        Assert.Equal(extent.Height * (0.5d - double.AsinPi(sun.Z)), row + 0.5d, 1d);
    }

    // --- [EMISSION]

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
    public void GrainAndSensorNoiseStayAnchoredInADetailOfTheirPicture() {
        PixelExtent extent = PixelExtent.Validated(512, 256).ThrowIfFail();
        PixelExtent detail = PixelExtent.Validated(23, 17).ThrowIfFail();
        Point origin = new(247, 27);
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(FilmGrain.Default), EffectSamples.Entry(SensorCapture.Default)]).ThrowIfFail();
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb);

        PixelFrame sheet = Drawn(context, Point.Empty);
        PixelFrame patch = Drawn(context with { Extent = detail, Window = Some((extent, origin)) }, origin);

        const int Reach = 2;
        Expect.Close([.. sheet.View.Span.Slice(origin.Y + Reach, origin.X + Reach, detail.Height - 2 * Reach, detail.Width - 2 * Reach)],
            [.. patch.View.Span.Slice(Reach, Reach, detail.Height - 2 * Reach, detail.Width - 2 * Reach)], 1e-6f);

        PixelFrame Drawn(EffectContext view, Point corner) {
            Picture steps = TextureSamples.Pass(PixelSamples.Create(view.Extent.Width, view.Extent.Height, p => new Vector4(new Vector3(p.X + corner.X < 256 ? 0.0625f : 1f), 1f)), view.Extent);
            return TestHost.Renderer.Rendered(chain.Graph(steps, view, EffectFiles.Create()).Run().Root, view.Extent).Run();
        }
    }
}
