using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Film", CpuCounterDiagnoser.ProcessCounters)]
public class FilmBenchmarks {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(1920, 1080).ThrowIfFail();
    private static readonly FilmPhotograph s_film = FilmPhotograph.Damaged with { Gauge = FilmGauge.Super16 };

    private readonly Picture _street = Picture.Of(Plates.Hdr(s_extent, new PixelContent.Colors(AlphaConvention.Associated), DeterministicLcg.DefaultSeed, static pixel => pixel with { W = 1f }));
    private MetalRenderer? _renderer;
    private int _next;

    [GlobalSetup]
    public void Prepare() {
        _renderer = MetalRenderer.Default.Run();
        Verify();
    }

    [Benchmark]
    public PixelFrame Photograph() {
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return Drawn(_next++);
    }

    [GlobalCleanup]
    public void Finish() {
        Verify();
        _renderer?.Dispose();
    }

    private void Verify() {
        (PixelFrame first, PixelFrame second, PixelFrame scene) = (Drawn(_next++), Drawn(_next++), DigestValidator.Required(_renderer).Rendered(_street, s_extent).Run());
        MetalGpuDiagnoser.ExpectCommandBuffers(3);
        DigestValidator.Require(nameof(Photograph), first.Digest != second.Digest && first.Digest != scene.Digest);
    }

    private PixelFrame Drawn(int frame)
        => DigestValidator.Required(_renderer).Rendered(new Picture.Filtered(_street, new ImageFilter.Photographed(
            s_film, new FilmRun(s_extent, NodaTime.Duration.FromSeconds(frame / 24d)), Gamut.StandardRgb)), s_extent).Run();
}
