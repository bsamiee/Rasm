using System.Numerics;
using CsCheck;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SortingAndReductionsTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void KeyedSortKeepsEqualKeysInInputOrderWithinEachRow(bool descending)
        => Gen.Int[-2, 2].Array[6].Sample(keys => {
            PixelExtent extent = PixelExtent.Validated(6, 2).ThrowIfFail();
            float[] firstRow = [2f, -0f, -3f, 0f, 2f, 1f];
            Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => new Vector4(p.Index, p.Y is 0 ? firstRow[p.X] : keys[p.X], p.X, 1f));
            Picture source = TextureSamples.Pass(pixels, extent);
            SortOrder order = SortOrder.Keyed.Validated(1, descending).ThrowIfFail();
            Vector4[] expected = [.. pixels.Chunk(extent.Width)
                .SelectMany(row => descending ? row.OrderByDescending(static pixel => pixel.Y) : row.OrderBy(static pixel => pixel.Y))];

            PixelFrame result = TestHost.Renderer.Rendered(new Picture.Sorted(source, order), extent).Run();

            Vector4[] actual = [.. result.View.Span];
            Assert.Equal(expected, actual);
        }, iter: 12, threads: 1);

    public static TheoryData<double, float[]> SpanOrder { get; } = new() {
        { 90d, [0.9f, 0.3f, 0.6f, 0.1f, 0.2f, 0.5f] },
        { 270d, [0.9f, 0.6f, 0.3f, 0.1f, 0.5f, 0.2f] },
    };

    [Theory]
    [MemberData(nameof(SpanOrder), DisableDiscoveryEnumeration = true)]
    public void VerticalSortKeepsOutOfRangeBarriersFixedAndOnlyReordersEachSpan(double heading, float[] expected) {
        float[] levels = [0.9f, 0.6f, 0.3f, 0.1f, 0.2f, 0.5f];
        PixelExtent extent = PixelExtent.Validated(2, levels.Length).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, p => new Vector4(new Vector3(p.X is 0 ? levels[p.Y] : 1f), 1f));
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Sorted(source, new SortOrder.Spans(imaging_measure.light, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()), 0.15f, 0.75f) { Heading = Angle.FromDegrees(heading) }), extent).Run();

        float[] actual = [.. Enumerable.Range(0, levels.Length).Select(y => result.View.Span[y, 0].X)];
        Expect.Close(expected, actual, 1e-5f);
        Assert.All(Enumerable.Range(0, levels.Length), y => Assert.Equal(Vector4.One, result.View.Span[y, 1]));
    }

    public static TheoryData<int, bool, float[]> PrefixSums { get; } = new() {
        { 0, false, [1f, 2f, 3f, 5f, 7f, 9f] },
        { 0, true, [0f, 0f, 0f, 1f, 2f, 3f] },
        { 1, false, [1f, 3f, 6f, 4f, 9f, 15f] },
        { 1, true, [0f, 1f, 3f, 0f, 4f, 9f] },
    };

    [Theory]
    [MemberData(nameof(PrefixSums))]
    public void PrefixSumsRestartOnTheSelectedAxisAndExcludeTheCurrentSampleOnRequest(int axis, bool exclusive, float[] expected) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.Index + 1f, 0f, 0f, 1f));
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.CumulativeSum(axis, exclusive)), extent).Run();

        Vector4[] texels = [.. result.View.Span];
        float[] actual = [.. texels.Select(static pixel => pixel.X)];
        Expect.Close(expected, actual, 1e-5f);
    }

    [Fact]
    public void NormalScoresGiveTiesTheirMidrankAndRankEachChannelIndependently() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        Vector4[] pixels = [
            new(9f, 0f, 5f, 1f), new(1f, 8f, 5f, 1f),
            new(9f, 2f, 5f, 1f), new(1f, 4f, 5f, 1f),
        ];
        Picture source = TextureSamples.Pass(pixels, extent);

        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Filtered(source, new ImageFilter.NormalScores()), extent).Run();

        float[] red = [0.67448975f, -0.67448975f, 0.67448975f, -0.67448975f];
        float[] green = [-1.15034938f, 1.15034938f, -0.31863936f, 0.31863936f];
        Vector4[] actual = [.. result.View.Span];
        Expect.Close(red, actual.Select(static p => p.X).ToArray(), 1e-4f);
        Expect.Close(green, actual.Select(static p => p.Y).ToArray(), 1e-4f);
        Assert.All(actual, static p => Assert.Equal(0f, p.Z, 1e-5f));
    }

    [Theory]
    [InlineData(0f, 1f, 0.125f, 4f)]
    [InlineData(0.25f, 0.75f, 0.25f, 2f)]
    [InlineData(0.5f, 0.5f, 1f, 1f)]
    public void PercentilesUseTheNearestRankOfCoveredSamplesAtEndpointsAndExactRankBoundaries(
        float low, float high, float expectedLow, float expectedHigh) {
        PixelExtent extent = PixelExtent.Validated(5, 2).ThrowIfFail();
        Vector4[] pixels = [
            new(2f, 0f, 1f, 1f), Vector4.Zero, new(0.125f, 0f, 0f, 1f), new(0.5f, 1f, 0f, 0.5f), new(0.25f, 0f, 0f, 1f),
            new(0.25f, 0.375f, 0f, 0.5f), new(0f, 0f, 4f, 1f), new(0f, 0f, 1f, 1f), new(0f, 0f, 3f, 1f), Vector4.Zero,
        ];
        Picture source = TextureSamples.Pass(pixels, extent);

        Seq<float> measured = TestHost.Renderer.Measured(source.Read(new Measurement.Percentiles(Fraction.Create(low), Fraction.Create(high)) { Of = imaging_measure.peak })).Run();

        Expect.Close([expectedLow, expectedHigh], [.. measured], 1e-5f);
    }

    [Fact]
    public async Task PercentilesRefuseAFrameWithoutCoveredSamples() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([Vector4.Zero, Vector4.Zero], extent);

        _ = await Expect.FailReasonAsync(TestHost.Renderer.Measured(source.Read(new Measurement.Percentiles(Fraction.MinValue, Fraction.MaxValue))), ImagingReason.NoSamples);
    }
}
