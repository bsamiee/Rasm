using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "GraphCache")]
public class GraphCacheBenchmarks : CacheBenchmarks {
    [Params(0, 2)]
    public int Channel { get; init; }

    private protected override PixelPass Transform(PixelPass input)
        => new PixelPass.Sorted(input, SortOrder.Keyed.Validated(Channel, descending: true).ThrowIfFail());
}
