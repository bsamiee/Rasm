using System.Diagnostics;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Frames;

namespace Rasm.RhinoCommon.Benchmarks.Render.Frames;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class RenderChannelBenchmarks {
    private Seq<Memory2D<float>> _planes;
    private ulong _expected;

    [Params(64, 1_920, 3_840)]
    public int Width { get; init; }

    [Params(1, 3, 4)]
    public int Channels { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int height = Width is 64 ? Width : Width * 9 / 16;
        ImmutableArray<Vector4> plate = new DeterministicLcg(DeterministicLcg.DefaultSeed).Generate(checked(Width * height), static (rng, index) =>
            rng.NextTriple(0d, 1d, (r, g, b) => new Vector4((float)r, (float)g, (float)b, 0.25f + 0.75f * (index % 8 / 7f)))).Items;
        _planes = toSeq(Range(0, Channels))
            .Map(channel => new Memory2D<float>([.. plate.Select(pixel => pixel[channel])], height, Width))
            .Strict();
        _expected = DigestValidator.RequireNonZeroDigest(nameof(Interleaved), DigestValidator.HashSpan([
            .. plate.Select(pixel => Channels switch {
                1 => new Vector4(pixel.X, pixel.X, pixel.X, 1f),
                3 => pixel with { W = 1f },
                4 => pixel,
                _ => throw new UnreachableException(),
            }),
        ]));
        Verify();
    }

    [Benchmark]
    public Memory2D<float> Interleaved() => RenderChannel.Interleaved(Width, _planes).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() {
        Memory2D<float> image = Interleaved();
        DigestValidator.Require(nameof(Interleaved), image.Width == Width * 4 && image.Height == _planes[0].Height);
        DigestValidator.RequireEqual(nameof(Interleaved), _expected, image.TryGetMemory(out Memory<float> pixels)
            ? DigestValidator.HashSpan(pixels.Span)
            : throw new InvalidDataException("The interleaved image is not contiguous."));
    }
}
