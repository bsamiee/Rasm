using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FiltersAndConvolutionTests {

    // --- [CONVOLUTION]

    [Fact]
    public void ACorrelationWeighsColumnsAcrossAndRowsDownFromTheMiddleOfItsKernel() {
        PixelExtent extent = PixelExtent.Validated(9, 7).ThrowIfFail();
        Picture source = extent.Sampled(static p => new Vector4(p.X, p.Y, p.X * p.Y, 1f));
        ImageFilter.Correlation filter = new(2, 3, [0.5f, 0.125f, 0.125f, 0.125f, 0f, 0.125f], WrapMode.Clamp);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, filter), extent).Run();

        Expect.Close(new Vector4(3.375f, 2.5f, 8.625f, 1f), result.View.Span[3, 4], 1e-5);
    }

    public static TheoryData<WrapMode, int, int, int> AsymmetricBorders { get; } = new() {
        { WrapMode.TransparentBlack, 7, 11, 156 },
        { WrapMode.TransparentBlack, 8, 11, 184 },
        { WrapMode.Clamp, 5, 35, 115 },
        { WrapMode.Clamp, 8, 35, 208 },
        { WrapMode.Periodic, 5, 115, 104 },
        { WrapMode.Periodic, 8, 187, 188 },
        { WrapMode.Mirror, 5, 51, 114 },
        { WrapMode.Mirror, 8, 51, 207 },
    };

    [Theory]
    [MemberData(nameof(AsymmetricBorders), DisableDiscoveryEnumeration = true)]
    public void AnAsymmetricPointSpreadConvolvesWithoutFlippingTheTapsOrLosingTheOuterColumns(WrapMode border, int width, int first, int last) {
        PixelExtent extent = PixelExtent.Validated(width, 3).ThrowIfFail();
        Picture source = extent.Sampled(static p => new Vector4(p.X + 1f, p.Y + 1f, 0f, 1f));
        Picture spread = TextureSamples.Pass([new(1f), new(2f), new(4f), new(8f), new(16f)]);

        PixelFrame convolved = TestHost.Renderer.Rendered(new Picture.Convolved(source, spread, border), extent).Run();

        Expect.Close([first / 31f, 57f / 31f, last / 31f], [convolved.View.Span[1, 0].X, convolved.View.Span[1, 2].X, convolved.View.Span[1, width - 1].X], 1e-4f);
    }

    [Fact]
    public void AFilterRefusesAnIncompleteKernelByItsCount() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Picture source = extent.Solid(Vector4.One);
        Fin<PixelFrame> Filtered(ImageFilter filter) => TestHost.Renderer.Rendered(new Picture.Filtered(source, filter), extent).RunSafe();

        Fault<MetalReason> refused = Expect.FailedReason(Filtered(new ImageFilter.Correlation(2, 3, [1f, 0f, 1f, 0f, 1f], WrapMode.Clamp)), MetalReason.Invalid);
        Assert.Contains("weight_count", $"{refused.Subject}", StringComparison.Ordinal);
        _ = Expect.FailedReason(Filtered(new ImageFilter.Dilate(2, 3, [0f, 0f, 0f, 0f, 0f])), ImagingReason.Miscounted);
    }

    // --- [GLASS]

    [Fact]
    public void AStripOfAPaneShowsItsRimAndLightWhereTheWholeDoes() {
        PixelExtent canvas = PixelExtent.Validated(120, 80).ThrowIfFail();
        Glass pane = new() {
            Front = None, Corner = ShortSideLength.Create(0.1f), Bezel = ShortSideLength.Create(0.05f), Thickness = ShortSideLength.Create(0.05f),
            Lamps = [EffectLamp.Aimed(new Vector3(-0.4f, 0f, 1f), Vector3.Zero, new Vector2(0.2f), new Vector3(20f))],
        };

        ReadOnlyMemory2D<Vector4> whole = Glazed(canvas, Point.Empty).View;
        Vector4 plain = whole.Span[40, 90];
        Vector4[] covered = [.. whole.Span.Slice(10, 0, 40, 30)];

        Assert.Contains(covered, pixel => Vector4.Distance(pixel, plain) > 0.01f);
        Expect.Close(covered, [.. Glazed(PixelExtent.Validated(30, 40).ThrowIfFail(), new Point(0, 10)).View.Span], 1e-3f);

        PixelFrame Glazed(PixelExtent extent, Point origin)
            => TestHost.Renderer.Rendered(new Picture.Filtered(extent.Solid(new Vector4(0.25f, 0.5f, 0.75f, 1f)), new GlassFilter(pane, canvas, origin, Gamut.StandardRgb)), extent).Run();
    }

    // --- [RESAMPLING]

    public static TheoryData<int, int, float[]> NearestScales { get; } = new() {
        { 5, 2, [1f, 3f] },
        { 3, 4, [0f, 1f, 1f, 2f] },
    };

    [Theory]
    [MemberData(nameof(NearestScales), DisableDiscoveryEnumeration = true)]
    public void NearestScalingPicksTheSourceTexelUnderEachOutputPixelCenter(int width, int scaledWidth, float[] expected) {
        PixelExtent extent = PixelExtent.Validated(width, 1).ThrowIfFail();
        PixelExtent scaled = PixelExtent.Validated(scaledWidth, 1).ThrowIfFail();
        Picture source = extent.Sampled(static p => new Vector4(p.X, 0f, 0f, 1f));

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.Scale(scaled, Resampling.Nearest)), scaled).Run();

        Vector4[] texels = [.. result.View.Span];
        Expect.Close(expected, [.. texels.Select(static texel => texel.X)], 1e-5f);
    }

    public static TheoryData<Resampling> WideScaleKernels { get; } = [
        Resampling.CatmullRom, Resampling.Lanczos,
    ];

    [Theory]
    [MemberData(nameof(WideScaleKernels), DisableDiscoveryEnumeration = true)]
    public void AScalingKernelWithSidelobesUsesNeighborsBeyondTheBilinearFootprint(Resampling sampling) {
        PixelExtent extent = PixelExtent.Validated(8, 3).ThrowIfFail();
        PixelExtent enlarged = PixelExtent.Validated(16, 6).ThrowIfFail();
        Picture source = extent.Sampled(static p => p.X < 4 ? Vector4.UnitW : Vector4.One);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.Scale(enlarged, sampling)), enlarged).Run();

        Assert.True(result.View.Span[2, 5].X < 0f);
        Assert.True(result.View.Span[2, 10].X > 1f);
        Assert.Equal(1f, result.View.Span[2, 5].X + result.View.Span[2, 10].X, 1e-5f);
    }

    // --- [LOCAL_FILTERS]

    [Fact]
    public void AnisotropicSmoothingPreservesFlatTranslucentLightThroughEveryLocalRadius() {
        PixelExtent extent = PixelExtent.Validated(19, 17).ThrowIfFail();
        Picture ramp = Picture.Table([Vector4.UnitW, Vector4.One]).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, new Vector4(0.125f, 0.25f, 0.375f, 0.5f));
        Kuwahara brush = Kuwahara.Default with { Radius = ShortSideLength.Of(4d, extent).ThrowIfFail() };

        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Filtered(TextureSamples.Pass(pixels, extent), new KuwaharaFilter(brush) { Radii = Some(ramp) }), extent).Run();

        Expect.Close(pixels, [.. image.View.Span], 5e-4f);
    }

    // --- [EDGES]

    public static TheoryData<EdgeOperator, float, float> DarkTexelResponses { get; } = new() {
        { EdgeOperator.Sobel, 2f / 4f, float.Sqrt(2f) / 4f },
        { EdgeOperator.Scharr, 10f / 16f, 3f * float.Sqrt(2f) / 16f },
        { EdgeOperator.Prewitt, 1f / 3f, float.Sqrt(2f) / 3f },
        { EdgeOperator.RobertsCross, 1f, 1f },
        { EdgeOperator.Kirsch, 5f / 15f, 5f / 15f },
        { EdgeOperator.Robinson, 2f / 4f, 2f / 4f },
    };

    [Theory]
    [MemberData(nameof(DarkTexelResponses), DisableDiscoveryEnumeration = true)]
    public void AnEdgeOperatorWeighsADarkTexelByItsPublishedTapsAndGain(EdgeOperator edge, float beside, float diagonal) {
        PixelExtent extent = PixelExtent.Validated(32, 16).ThrowIfFail();
        Picture input = extent.Sampled(static p => p is { X: 16, Y: 8 } ? Vector4.UnitW : Vector4.One);

        PixelFrame response = TestHost.Renderer.Rendered(edge.Detected(input, EdgeChannel.Luma, Gamut.StandardRgb, 0d), extent).Run();

        Assert.Equal(0f, response.View.Span[3, 5].X, 1e-5f);
        Assert.Equal(beside, response.View.Span[8, 17].X, 1e-5f);
        Assert.Equal(diagonal, response.View.Span[9, 17].X, 1e-5f);
    }

    [Fact]
    public void ObjectContoursUseLocalWidthEvenWhenDepthDoesNotChangeAtTheBoundary() {
        PixelExtent extent = PixelExtent.Validated(48, 16).ThrowIfFail();
        Picture matte = Picture.Table([Vector4.UnitW, Vector4.UnitW, Vector4.One, Vector4.One]).ThrowIfFail();
        Picture ids = extent.Sampled(static p => new Vector4(p.X is >= 9 and < 39 ? 1f : 2f));
        Picture flat = extent.Solid(Vector4.One);
        ContourLine outline = new(Vector4.UnitW, new VaryingNumber(6f, Coverage: Some(matte)), (new ContourMarks.Identity(), ids));
        Outlines draw = new(outline) { Depth = Some(flat), Paper = Vector4.One };

        PixelFrame image = TestHost.Renderer.Rendered(new Picture.Filtered(flat, draw), extent).Run();

        Assert.Equal(Vector4.One, image.View.Span[8, 9]);
        Assert.Equal(Vector4.One, image.View.Span[8, 24]);
        Assert.Equal(Vector4.UnitW, image.View.Span[8, 39]);
    }
}
