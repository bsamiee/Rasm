using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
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
    private static readonly Picture s_blank = s_drawing.Size.Solid(Vector4.Zero);
    private static readonly PlotColumns s_level = new(3, PlotColumn.Index, PlotColumn.Constant(1d));

    private static BufferLease Leased<T>(params ReadOnlySpan<T> values) where T : unmanaged => TestHost.Renderer.Textures.Leased(values).ThrowIfFail();
    private static PlotColumn Column(BufferLease values, Option<(BufferLease Bits, int Offset)> present = default) => PlotColumn.Of<float>(values, 0, present: present).ThrowIfFail();
    private static ReducedLines Reduced(params Seq<PlotColumns> lines) => s_drawing.Reduced(lines).ThrowIfFail();

    private static IO<PixelFrame> Banded(ReducedLines lines, Option<int> lower = default)
        => IO.lift(lines.Band(s_blank, 0, PlotResponse.Color(Vector4.One), lower)).Bind(static band => TestHost.Renderer.Rendered(band));

    // --- [COLUMNS]

    [Fact]
    public async Task AColumnReadsScalarsOfAnyWidthWhereTheirBytesLie() {
        await AssertReadAsync<Half>();
        await AssertReadAsync<float>();
        await AssertReadAsync<double>();

        static async Task AssertReadAsync<T>() where T : unmanaged, INumber<T> {
            const int Offset = 1;
            int stride = Unsafe.SizeOf<T>() + Offset;
            Span<byte> bytes = stackalloc byte[s_level.Count * stride];
            bytes.Clear();
            for (int row = 0; row < s_level.Count; row++)
                MemoryMarshal.Write(bytes[(Offset + row * stride)..], T.CreateChecked(0.5f * (row + 1)));

            using BufferLease values = Leased(bytes);
            ReducedLines line = Reduced(s_level with { Up = PlotColumn.Of<T>(values, 0, offset: Offset, stride: stride).ThrowIfFail() });
            ReadOnlySpan<vector_joint> joints = (await TestHost.Renderer.Measured(line.Joints.Read<vector_joint>()).RunTestAsync()).Span;
            Assert.Equal((0.5f, 1f, 1.5f), (joints[0].values.Y, joints[1].values.Y, joints[2].values.Y));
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

    // --- [LINES]

    [Theory]
    [InlineData(16_777_217, 44)]
    [InlineData(16_777_218, 16_777_218)]
    public void LinesKeepEveryRowUnlessTheirOrderIsCertain(int rows, int expected)
        => Assert.Equal(expected, Reduced(s_level with { Count = rows }).Joints.Count);

    [Fact]
    public void ALineWithoutRowsPageOrPlaceIsRefused() {
        ReducedLines line = Reduced(s_level);

        Assert.Equal((0, 7), line.RunRange(0).ThrowIfFail());
        _ = Expect.FailedReason(s_drawing.Reduced([]), ImagingReason.Range);
        _ = Expect.FailedReason(s_drawing.Reduced([s_level with { Count = -1 }]), ImagingReason.Range);
        _ = Expect.FailedReason(s_drawing.Reduced([s_level], pixel: 0f), ImagingReason.Range);
        _ = Expect.FailedReason(line.RunRange(1), ImagingReason.Range);
        _ = Expect.FailedReason(line.Band(s_blank, 0, PlotResponse.Color(Vector4.One), lower: -1), ImagingReason.Range);
    }

    [Fact]
    public void EachLineKeepsRoomForItsOwnRows() {
        using BufferLease values = Leased(1f, 2f, 1f, 2f, 1f);
        PlotColumns five = new(5, PlotColumn.Index, Column(values));
        ReducedLines lines = Reduced(five, five with { Count = 0 }, five with { Count = 4 });

        Assert.Equal((12, 12, 6, 3, 3), (lines.Joints.Count, lines.Distances.Count, lines.Runs.Count, lines.Counts.Count, lines.Paths.Count));
        Assert.Equal([(0, 3), (3, 1), (4, 2)], Enumerable.Range(0, 3).Select(line => lines.RunRange(line).ThrowIfFail()));
    }

    [Fact]
    public async Task APathEndsAtTheLastJointWrittenPastItsGap() {
        using BufferLease values = Leased(0.5f, 1f, 1.5f, 2f, 1f);
        using BufferLease present = Leased<byte>(0b0_1101);
        PlotColumns five = new(5, PlotColumn.Index, Column(values, (present, 0)));
        ReducedLines lines = Reduced(five with { Count = 0 }, five, five with { Count = 3, Up = Column(values) });

        (ReadOnlyMemory<vector_ribbon_path> paths, ReadOnlyMemory<MTLDispatchThreadgroupsIndirectArguments> counts, ReadOnlyMemory<vector_joint> joints) =
            await TestHost.Renderer.Measured((lines.Paths.Read<vector_ribbon_path>(), lines.Counts.Read<MTLDispatchThreadgroupsIndirectArguments>(), lines.Joints.Read<vector_joint>())
                .Apply(static (paths, counts, joints) => (paths, counts, joints)).As()).RunTestAsync();
        MTLDispatchThreadgroupsIndirectArguments runs = counts.Span[1];
        ReadOnlySpan<vector_joint> written = joints.Span[2..5];

        Assert.Equal(3, paths.Length);
        Assert.Equal(((0u, 0u, 0u), (2u, 3u, 0u), (8u, 3u, 0u)), (Path(paths.Span[0]), Path(paths.Span[1]), Path(paths.Span[2])));
        Assert.Equal((2u, 1u, 1u), (runs.ThreadGroupsPerGrid1, runs.ThreadGroupsPerGrid2, runs.ThreadGroupsPerGrid3));
        Assert.Equal(((0f, true), (2f, false), (3f, true)), (Joint(written[0]), Joint(written[1]), Joint(written[2])));

        static (uint, uint, uint) Path(vector_ribbon_path path) => (path.first_joint, path.joint_count, path.closed);
        static (float, bool) Joint(vector_joint joint) => (joint.values.Z, joint.width < 0f);
    }

    // --- [BANDS]

    [Fact]
    public async Task ABandLeavesTheGapOfItsLineOpen() {
        using BufferLease values = Leased(1f, 1f, 1f, 1f, 1f);
        using BufferLease present = Leased<byte>(0b1_1011);

        PixelFrame drawn = await Banded(Reduced(new PlotColumns(5, PlotColumn.Index, Column(values, (present, 0))))).RunTestAsync();
        ReadOnlySpan<Vector4> row = drawn.View.Span.GetRowSpan(6);

        Assert.Equal(s_drawing.Size, drawn.Size);
        Expect.Coverage(1f, row[..2], 1e-3f);
        Expect.Coverage(0f, row[2..6], 1e-3f);
        Expect.Coverage(1f, row[6..], 1e-3f);
        Expect.Coverage(0f, drawn.View.Span.GetRowSpan(1), 1e-3f);
    }

    [Fact]
    public async Task ABandFollowsAFloorWithMoreRowsThanItsLine() {
        using BufferLease across = Leased(0f, 2f, 4f);
        using BufferLease top = Leased(2f, 2f, 2f);
        using BufferLease floor = Leased(1f, 1f, 1f, 0f, 0f);

        ReducedLines lines = Reduced(new PlotColumns(3, Column(across), Column(top)), new PlotColumns(5, PlotColumn.Index, Column(floor)));
        PixelFrame drawn = await Banded(lines, lower: 1).RunTestAsync();
        ReadOnlySpan<Vector4> bottom = drawn.View.Span.GetRowSpan(drawn.Size.Height - 1);

        Assert.Equal(s_drawing.Size, drawn.Size);
        Expect.Coverage(1f, drawn.View.Span.GetRowSpan(1), 1e-3f);
        Expect.Coverage(0f, bottom[..4], 1e-3f);
        Expect.Coverage(1f, bottom[6..], 1e-3f);
    }
}
