using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Fourier", "Sorting")]
public class FourierAndSortingBenchmarks : MetalFixtureBenchmarks {
    private const int SpreadSide = 31;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    [GlobalSetup(Target = nameof(FourierConvolution))]
    public void PrepareFourier() {
        PixelExtent extent = MetalFixtures.Extent(Size);
        PixelExtent spreadExtent = PixelExtent.Validated(SpreadSide, SpreadSide).ThrowIfFail();
        Vector4[] kernel = [.. Enumerable.Repeat(Vector4.One, spreadExtent.Width * spreadExtent.Height)];
        PixelPass pass = new PixelPass.Convolved(new PixelPass.Frame(), MetalFixtures.DataPass(kernel, spreadExtent), WrapMode.Clamp);
        Prepare(new(extent, pass, seed: 251u));
        VerifyFourier();
    }

    [GlobalSetup(Target = nameof(SortRowsByChannel))]
    public void PrepareSort() {
        PixelExtent extent = MetalFixtures.Extent(Size);
        Prepare(new(extent, new PixelPass.Sorted(new PixelPass.Frame(), SortOrder.Keyed.Validated(0, descending: true).ThrowIfFail()), seed: 252u));
        VerifySort();
    }

    [Benchmark]
    public MTLCommandBufferStatus FourierConvolution() => Fixture.Run();

    [Benchmark]
    public MTLCommandBufferStatus SortRowsByChannel() => Fixture.Run();

    [GlobalCleanup(Target = nameof(FourierConvolution))]
    public void CleanupFourier() => VerifyAndDispose(VerifyFourier);

    [GlobalCleanup(Target = nameof(SortRowsByChannel))]
    public void CleanupSort() => VerifyAndDispose(VerifySort);

    private void VerifyFourier() {
        PixelExtent extent = Fixture.OutputExtent;
        Vector4[] source = MetalFixtures.Read(Fixture.Frame.Read, extent);
        Vector4[] filtered = MetalFixtures.Read(Fixture.Frame.Write, extent);
        const int Radius = SpreadSide / 2;
        DigestValidator.Require("Metal.Fourier.Convolution", (
            from y in new[] { 0, extent.Height / 2, extent.Height - 1 }
            from x in new[] { 0, extent.Width / 2, extent.Width - 1 }
            let expected = (from dy in Enumerable.Range(-Radius, SpreadSide)
                            from dx in Enumerable.Range(-Radius, SpreadSide)
                            select source[(int.Clamp(y + dy, 0, extent.Height - 1) * extent.Width) + int.Clamp(x + dx, 0, extent.Width - 1)])
                .Aggregate(Vector4.Zero, static (sum, pixel) => sum + pixel) / (SpreadSide * SpreadSide)
            select Vector4.Distance(expected, filtered[(y * extent.Width) + x])).All(static distance => distance <= 1e-2f));
    }

    private void VerifySort() {
        PixelExtent extent = Fixture.OutputExtent;
        Vector4[] source = MetalFixtures.Read(Fixture.Frame.Read, extent);
        Vector4[] sorted = MetalFixtures.Read(Fixture.Frame.Write, extent);
        Vector4[] expected = [.. Enumerable.Range(0, extent.Height).SelectMany(row => source.AsSpan(row * extent.Width, extent.Width).ToArray().OrderByDescending(static pixel => pixel.X))];
        DigestValidator.RequireEqual("Metal.Sort.Row", DigestValidator.HashSpan(expected), DigestValidator.HashSpan(sorted));
    }
}
