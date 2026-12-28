using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Painting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TilingTests {
    [Theory]
    [InlineData(double.NaN)]
    [InlineData(-1d)]
    [InlineData(double.NegativeInfinity)]
    public void CellMeansRefusesAnUndefinedOrNegativePitch(double pitch)
        => _ = Expect.FailedReason(Tiling.CellMeans.Fit(new Picture.Frame(), PixelExtent.Validated(8, 4).ThrowIfFail(), pitch, 1d), ImagingReason.Range);

    [Theory]
    [InlineData(double.PositiveInfinity, 1)]
    [InlineData(0d, 8)]
    [InlineData(3d, 3)]
    [InlineData(16d, 1)]
    public void CellMeansRoundsPixelsPerPitchIntoTheFrame(double pitch, int across)
        => Assert.Equal(PixelExtent.Validated(across, 4).ThrowIfFail(),
            Tiling.CellMeans.Fit(new Picture.Frame(), PixelExtent.Validated(8, 4).ThrowIfFail(), pitch, 1d).ThrowIfFail().Extent);
}
