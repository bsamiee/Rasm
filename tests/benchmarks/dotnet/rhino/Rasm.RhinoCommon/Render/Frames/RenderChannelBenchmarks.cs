using System.Numerics;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Render.Frames;

namespace Rasm.RhinoCommon.Benchmarks.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Render")]
public class RenderChannelBenchmarks {
    private Seq<Memory2D<float>> _planes;
    private ulong _expected;

    [Params(64, 1_920, 3_840)]
    public int Width { get; init; }

    [Params(1, 3)]
    public int Channels { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int height = Width is 64 ? Width : Width * 9 / 16;
        Vector4[] plate = [
            .. new DeterministicLcg(DeterministicLcg.DefaultSeed).Generate(checked(Width * height), static (rng, index) => {
                (float red, DeterministicLcg first) = rng.NextSingle();
                (float green, DeterministicLcg second) = first.NextSingle();
                (float blue, DeterministicLcg next) = second.NextSingle();
                return (new Vector4(red, green, blue, 0.25f + 0.75f * (index % 8 / 7f)), next);
            }).Items,
        ];
        _planes = toSeq(Range(0, Channels))
            .Map(channel => new Memory2D<float>(System.Array.ConvertAll(plate, pixel => pixel[channel]), height, Width))
            .Strict();
        _expected = DigestValidator.RequireNonZeroDigest(nameof(Interleaved), DigestValidator.HashSpan<Vector4>(System.Array.ConvertAll(plate, pixel =>
            Channels is 1 ? new Vector4(pixel.X, pixel.X, pixel.X, 1f) : new Vector4(pixel.X, pixel.Y, pixel.Z, 1f))));
        Verify();
    }

    [Benchmark]
    public Memory2D<float> Interleaved() => RenderChannel.Interleaved(Width, _planes).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() {
        Memory2D<float> image = Interleaved();
        DigestValidator.Require(nameof(Interleaved), image.Width == Width * 4 && image.Height == _planes[0].Height);
        DigestValidator.RequireEqual(nameof(Interleaved), _expected, image.TryGetMemory(out Memory<float> pixels)
            ? DigestValidator.HashSpan<float>(pixels.Span)
            : throw new InvalidDataException("The interleaved image is not contiguous."));
    }
}
