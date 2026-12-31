using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Film", CpuCounterDiagnoser.ProcessCounters)]
public class FilmBenchmarks : RendererBenchmarks {
    private static readonly FilmPhotograph s_film = FilmPhotograph.Damaged with { Gauge = FilmGauge.Super16 };

    private readonly Picture _street = Picture.Of(Plates.Hdr(PixelExtent.Reference, new PixelContent.Colors(AlphaConvention.Associated), map: static pixel => pixel with { W = 1f }));
    private int _next;

    [Benchmark]
    public PixelFrame Photograph() {
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return Drawn(_next++);
    }

    private PixelFrame Drawn(int frame)
        => Resource.Rendered(new Picture.Filtered(_street, new FilmFilter(
            s_film, new FilmRun(PixelExtent.Reference, NodaTime.Duration.FromSeconds(frame / 24d)), Gamut.StandardRgb)), PixelExtent.Reference).Run();

    protected override void Verify() {
        (PixelFrame first, PixelFrame second, PixelFrame scene) = (Drawn(_next++), Drawn(_next++), Resource.Rendered(_street, PixelExtent.Reference).Run());
        MetalGpuDiagnoser.ExpectCommandBuffers(3);
        DigestValidator.Require(nameof(Photograph), first.Digest != second.Digest && first.Digest != scene.Digest);
    }
}
