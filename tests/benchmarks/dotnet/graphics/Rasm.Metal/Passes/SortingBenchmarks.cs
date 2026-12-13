using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SortingRegime {
    Shuffled = 0,
    Ascending = 1,
    Descending = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Sorting")]
public class SortingBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public Resolution Size { get; init; }

    [ParamsAllValues]
    public SortingRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = Size.Extent;
        Start(
            new PixelPass.Sorted(new PixelPass.Frame(), SortOrder.Keyed.Validated(0, descending: true).ThrowIfFail()),
            Seq(253u, 254u).Map(seed => MetalFixtures.Frame(extent, Rows(MetalFixtures.Plate(extent, seed), extent.Width, Regime), extent)).Strict(),
            static (frame, sorted) => DigestValidator.HashSpan(Rows(MetalFixtures.Pixels(frame.Read), (int)frame.Read.Width, SortingRegime.Descending)) == DigestValidator.HashSpan(sorted));
    }

    private static Vector4[] Rows(Vector4[] pixels, int width, SortingRegime regime)
        => [.. pixels.Chunk(width).SelectMany(row => regime switch {
            SortingRegime.Ascending => row.OrderBy(static pixel => pixel.X),
            SortingRegime.Descending => row.OrderByDescending(static pixel => pixel.X),
            SortingRegime.Shuffled => row.Index().OrderBy(static entry => (uint)entry.Index * 2_654_435_761u).Select(static entry => entry.Item),
        })];
}
