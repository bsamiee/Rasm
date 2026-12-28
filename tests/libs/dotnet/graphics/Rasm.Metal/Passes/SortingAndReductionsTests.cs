using System.Numerics;
using CsCheck;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Testing;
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
}
