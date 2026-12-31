using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlotGeometryTests {
    private static readonly PlotDrawing s_drawing = new(PixelExtent.Validated(8, 8).ThrowIfFail(), new PlotScale(0f, 4f), new PlotScale(0f, 2f));
    private static readonly PlotColumns s_level = new(3, PlotColumn.Index, PlotColumn.Constant(1d));

    private static BufferLease Leased<T>(params ReadOnlySpan<T> values) where T : unmanaged => TestHost.Renderer.Textures.Leased(values).ThrowIfFail();

    private static PlotColumn Column(BufferLease values, Option<(BufferLease Bits, int Offset)> present = default) => PlotColumn.Of<float>(values, 0, present: present).ThrowIfFail();

    private static ReducedLines Reduced(params Seq<PlotColumns> lines) => s_drawing.Reduced(lines).ThrowIfFail();

    private static async Task<Vector4[]> BandedAsync(ReducedLines lines, Option<int> lower = default) {
        Picture band = lines.Band(s_drawing.Size.Solid(Vector4.Zero), 0, PlotResponse.Color(Vector4.One), lower).ThrowIfFail();
        PixelFrame drawn = await TestHost.Renderer.Rendered(band).RunAsync(TestContext.Current.CancellationToken);
        return [.. drawn.View.Span];
    }

    private static float[] Coverage(Vector4[] pixels, int row) => [.. pixels.Skip(row * s_drawing.Size.Width).Take(s_drawing.Size.Width).Select(static pixel => pixel.W)];

    // --- [COLUMNS]

    [Fact]
    public async Task AColumnReadsScalarsOfAnyWidthWhereTheirBytesLie() {
        float[] expected = [0.5f, 1f, 1.5f];

        Assert.Equal(expected, await ReadAsync<Half>(stride: 3));
        Assert.Equal(expected, await ReadAsync<float>(stride: 5));
        Assert.Equal(expected, await ReadAsync<double>(stride: 9));

        static async Task<IEnumerable<float>> ReadAsync<T>(int stride) where T : unmanaged, INumber<T> {
            byte[] bytes = new byte[1 + 3 * stride];
            for (int row = 0; row < 3; row++)
                MemoryMarshal.Write(bytes.AsSpan(1 + row * stride), T.CreateChecked(0.5f * (row + 1)));
            using BufferLease values = Leased<byte>(bytes);
            ReducedLines line = Reduced(new PlotColumns(3, PlotColumn.Index, PlotColumn.Of<T>(values, 0, offset: 1, stride: stride).ThrowIfFail()));
            ReadOnlyMemory<vector_joint> joints = await TestHost.Renderer.Measured(line.Joints.Read<vector_joint>()).RunAsync(TestContext.Current.CancellationToken);
            return joints[..3].ToArray().Select(static joint => joint.values.Y);
        }
    }

    // --- [BUCKETS]

    [Theory]
    [InlineData(0.25d - 4_294_967_296d, 0u)]
    [InlineData(4_294_967_296d - 0.25d, 0xFFFF_FFFEu)]
    public void BucketsOfOnePlaceKeepTheirNumberOnEitherSideOfTheOrigin(double origin, uint number) {
        chart_buckets buckets = ChartGeometry.chart_buckets_over((s_drawing with { Across = new PlotScale(0f, 0f) }).Frame, 1f, InternalMetalTypes.chart_most_buckets, origin);

        Assert.Equal((1f, -1f, 3u, number), (buckets.size, buckets.first, buckets.count, buckets.number));
    }

    [Fact]
    public void LinesKeepEveryRowUnlessTheirOrderIsCertain()
        => Assert.Equal([44, 16_777_218], Seq(16_777_217, 16_777_218).Map(static rows => Reduced(s_level with { Count = rows }).Joints.Count));

    [Fact]
    public void ALineWithoutRowsPageOrPlaceIsRefused() {
        ReducedLines line = Reduced(s_level);

        Assert.Equal((0, 7), line.RunRange(0).ThrowIfFail());
        _ = Expect.FailedReason(s_drawing.Reduced([]), ImagingReason.Range);
        _ = Expect.FailedReason(s_drawing.Reduced([s_level with { Count = -1 }]), ImagingReason.Range);
        _ = Expect.FailedReason(s_drawing.Reduced([s_level], pixel: 0f), ImagingReason.Range);
        _ = Expect.FailedReason(line.RunRange(1), ImagingReason.Range);
        _ = Expect.FailedReason(line.Band(s_drawing.Size.Solid(Vector4.Zero), 0, PlotResponse.Color(Vector4.One), lower: -1), ImagingReason.Range);
    }

    // --- [LINES]

    [Fact]
    public void EachLineKeepsRoomForItsOwnRows() {
        using BufferLease values = Leased(1f, 2f, 1f, 2f, 1f);
        PlotColumns five = new(5, PlotColumn.Index, Column(values));
        ReducedLines lines = Reduced(five, five with { Count = 0 }, five with { Count = 4 });

        Assert.Equal((12, 12, 6, 3, 3), (lines.Joints.Count, lines.Distances.Count, lines.Runs.Count, lines.Counts.Count, lines.Paths.Count));
        Assert.Equal<(int, int)>([(0, 3), (3, 1), (4, 2)], Enumerable.Range(0, 3).Select(line => lines.RunRange(line).ThrowIfFail()));
    }

    [Fact]
    public async Task APathEndsAtTheLastJointWrittenPastItsGap() {
        using BufferLease values = Leased(0.5f, 1f, 1.5f, 2f, 1f);
        using BufferLease present = Leased<byte>(0b0_1101);
        PlotColumns five = new(5, PlotColumn.Index, Column(values, (present, 0)));
        ReducedLines lines = Reduced(five with { Count = 0 }, five, five with { Count = 3, Up = Column(values) });

        (ReadOnlyMemory<vector_ribbon_path> paths, ReadOnlyMemory<(uint, uint, uint)> counts, ReadOnlyMemory<vector_joint> joints) = await TestHost.Renderer.Measured(
            (lines.Paths.Read<vector_ribbon_path>(), lines.Counts.Read<(uint, uint, uint)>(), lines.Joints.Read<vector_joint>()).Apply(static (paths, counts, joints) => (paths, counts, joints)).As())
            .RunAsync(TestContext.Current.CancellationToken);
        vector_joint[] written = joints[2..5].ToArray();

        Assert.Equal<(uint, uint, uint)>([(0u, 0u, 0u), (2u, 3u, 0u), (8u, 3u, 0u)], paths.ToArray().Select(static path => (path.first_joint, path.joint_count, path.closed)));
        Assert.Equal((2u, 1u, 1u), counts.Span[1]);
        Assert.Equal([0f, 2f, 3f], written.Select(static joint => joint.values.Z));
        Assert.Equal([true, false, true], written.Select(static joint => joint.width < 0f));
    }

    // --- [BANDS]

    [Fact]
    public async Task ABandLeavesTheGapOfItsLineOpen() {
        using BufferLease values = Leased(1f, 1f, 1f, 1f, 1f);
        using BufferLease present = Leased<byte>(0b1_1011);

        Vector4[] drawn = await BandedAsync(Reduced(new PlotColumns(5, PlotColumn.Index, Column(values, (present, 0)))));

        Expect.Close([1f, 1f, 0f, 0f, 0f, 0f, 1f, 1f], Coverage(drawn, 6), 1e-3f);
        Expect.Close(new float[8], Coverage(drawn, 1), 1e-3f);
    }

    [Fact]
    public async Task ABandFollowsAFloorWithMoreRowsThanItsLine() {
        using BufferLease across = Leased(0f, 2f, 4f);
        using BufferLease top = Leased(2f, 2f, 2f);
        using BufferLease floor = Leased(1f, 1f, 1f, 0f, 0f);

        Vector4[] drawn = await BandedAsync(Reduced(new PlotColumns(3, Column(across), Column(top)), new PlotColumns(5, PlotColumn.Index, Column(floor))), lower: 1);

        Assert.All(Coverage(drawn, 1), static alpha => Assert.Equal(1f, alpha, 1e-3f));
        Expect.Close([0f, 0f, 0f, 0f, 1f, 1f], [.. Coverage(drawn, 7)[..4], .. Coverage(drawn, 7)[6..]], 1e-3f);
    }
}
