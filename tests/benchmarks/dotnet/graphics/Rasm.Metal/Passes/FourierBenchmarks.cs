using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Fourier")]
public class FourierBenchmarks : FramePassBenchmarks {
    [ParamsAllValues]
    public Resolution Size { get; init; }

    [Params(15, 63)]
    public int Spread { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelExtent spread = PixelExtent.Validated(Spread, Spread).ThrowIfFail();
        Start(
            new PixelPass.Convolved(new PixelPass.Frame(), MetalFixtures.Data(spread, [.. Enumerable.Repeat(Vector4.One, Spread * Spread)]), WrapMode.Clamp),
            MetalFixtures.Plates(Size.Extent, [251u, 252u]), Boxed);
    }

    private bool Boxed(FrameTextures frame, Vector4[] filtered) {
        (int width, int height, int reach) = ((int)frame.Read.Width, (int)frame.Read.Height, Spread / 2);
        Vector4[] source = MetalFixtures.Pixels(frame.Read);
        return (from y in new[] { 0, height / 2, height - 1 }
                from x in new[] { 0, width / 2, width - 1 }
                let expected = (from dy in Enumerable.Range(-reach, Spread)
                                from dx in Enumerable.Range(-reach, Spread)
                                select source[(int.Clamp(y + dy, 0, height - 1) * width) + int.Clamp(x + dx, 0, width - 1)])
                    .Aggregate(Vector4.Zero, static (sum, pixel) => sum + pixel) / (Spread * Spread)
                select Vector4.Distance(expected, filtered[(y * width) + x])).All(static distance => distance <= 1e-2f);
    }
}
