using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ReliefTests {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(5, 4).ThrowIfFail();

    private static ReliefGrid Grid(Vector2 texel) => new(UnitsNet.Length.FromMeters(texel.X), UnitsNet.Length.FromMeters(texel.Y));

    private static Picture Rising(PixelExtent extent, Func<Vector2, float> height)
        => TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(height(new(sample.X, sample.Y)))), extent);

    private static async Task<Vector4[]> MeasuredAsync(Picture heights, ImageFilter.ReliefMap relief) {
        PixelFrame measured = await TestHost.Renderer.Rendered(new Picture.Filtered(heights, relief)).RunAsync(TestContext.Current.CancellationToken);
        return [.. measured.View.Span];
    }

    [Fact]
    public async Task ARampLeansItsNormalByItsRiseOverTheTexelSizeInMetersAndAcrossThePeriodicSeam() {
        ReliefGrid grid = Grid(new(0.001f, 0.002f)) with { Across = WrapMode.Periodic };

        Vector4[] normals = await MeasuredAsync(Rising(s_extent, static at => at.X * 0.002f + at.Y * 0.001f), new(grid, new ReliefMeasure.Normals()));

        Assert.All(normals, static (normal, at) => Expect.Close(Vector3.Normalize(new(at % s_extent.Width is 0 or 4 ? 3f : -2f, 0.5f, 1f)), normal.AsVector3(), 1e-3));
    }

    [Fact]
    public async Task AValleySeenAsOneTexelLiesFlatAndHidesTheSpreadOfItsSlopes() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Picture valley = Rising(extent, static at => float.Abs(at.X - 3.5f) * 0.0005f);
        ReliefGrid grid = Grid(new(0.001f));

        Vector4 normal = Assert.Single(await MeasuredAsync(valley, new(grid, new ReliefMeasure.Normals { Halvings = 3 })));
        Vector4 variance = Assert.Single(await MeasuredAsync(valley, new(grid, new ReliefMeasure.Variance(3))));

        Expect.Close(new Vector4(0f, 0f, 1f, 1f), normal, 1e-3);
        Expect.Close(new Vector3(0.203125f, 0f, 0f), variance.AsVector3(), 1e-3);
    }

    [Fact]
    public async Task AReliefIsRefusedTheMeasureItAlreadyHolds()
        => await Expect.FailReasonAsync(
            TestHost.Renderer.Rendered(new Picture.Filtered(Rising(s_extent, static _ => 0f), new ImageFilter.ReliefMap(Grid(new(0.001f)), new ReliefMeasure.Heights()))), ImagingReason.Unsupported);
}
