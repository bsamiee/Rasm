using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "GraphCache")]
public class GraphCacheBenchmarks : CacheBenchmarks {
    private const int Shapes = 1_024;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    private protected override (IDisposable Cache, Func<long, long> Probe) Opened()
        => new GraphCache(MetalFixtures.Device) switch {
            var cache => (cache, key => cache.Cached(new ChannelSort(Shape(key), 0, Descending: true)).Map(static held => {
                using (held)
                    return (long)held.Value.Feeds.Count;
            }).ThrowIfFail()),
        };

    private PixelExtent Shape(long key)
        => PixelExtent.Validated(Size.Extent.Width - (int)(key switch { 0L => 0L, _ => 1L + (key % (Shapes - 1)) }), Size.Extent.Height).ThrowIfFail();
}
