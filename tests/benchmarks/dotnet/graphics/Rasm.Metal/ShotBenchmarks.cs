using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Shot", CpuCounterDiagnoser.ProcessCounters)]
public class ShotBenchmarks : RendererBenchmarks {
    private const int Frames = 16;
    private const double Rate = 24d;

    private static readonly EffectContext s_print = new(PixelExtent.Validated(1280, 720).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb);

    private static readonly Clip s_clip = new("dancer.mov");

    private readonly EffectChain _chain = EffectCatalog.Standard.Chain(CodedVideo.PacketLoss with { Clip = s_clip }).ThrowIfFail();
    private readonly EffectFiles _files = EffectFiles.Create();
    private Seq<Picture> _street;
    private PictureSequence? _dancer;
    private int _rendering = 1;
    private int _next;

    protected override void Begin() {
        PixelExtent clip = s_print.Extent.Reduced(2);
        _street = Plated(s_print.Extent, seed: 0);
        Seq<Picture> dancer = Plated(clip, seed: Frames);
        _dancer = new PictureSequence(clip, Rate, index => dancer[index]) { Count = Frames };
        _ = toSeq(Range(0, Frames)).Iter(frame => ignore(Drawn(frame, rendering: 0)));
        MetalGpuDiagnoser.ExpectCommandBuffers(2 * Frames);
        Verify();
    }

    private static Seq<Picture> Plated(PixelExtent extent, int seed)
        => toSeq(Range(0, Frames)).Map(frame => Picture.Of(Plates.Hdr(extent, new PixelContent.Colors(AlphaConvention.Associated), seed + frame, static pixel => pixel with { W = 1f }))).Strict();

    [Benchmark]
    public PixelFrame Forward() {
        (int turn, int frame) = int.DivRem(_next++, Frames);
        MetalGpuDiagnoser.ExpectCommandBuffers(2);
        return Drawn(frame, _rendering + turn);
    }

    [Benchmark]
    public PixelFrame Back() {
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return Drawn(Frames - 1 - _next++ % Frames, rendering: 0);
    }

    protected override void Verify() {
        int fresh = _rendering + _next / Frames + 1;
        (PixelFrame sought, PixelFrame shown, PixelFrame earlier) = (Drawn(Frames / 2, fresh), Drawn(Frames / 2, rendering: 0), Drawn(Frames / 2 - 1, rendering: 0));
        MetalGpuDiagnoser.ExpectCommandBuffers(Frames / 2 + 1 + 3);
        (_rendering, _next) = (fresh + 1, 0);
        DigestValidator.Require(nameof(Back), sought.Digest == shown.Digest && shown.Digest != earlier.Digest);
    }

    private PixelFrame Drawn(int frame, int rendering)
        => Resource.Rendered(_chain.Graph(_street[frame], s_print with {
            Time = NodaTime.Duration.FromSeconds(frame / Rate),
            Shot = new Shot(Rate, number => new UInt128((ulong)rendering, (ulong)number), (number, _) => (_street[number], s_print)),
            Clips = [(s_clip.Source, DigestValidator.Required(_dancer))],
        }, _files).Run().Root, s_print.Extent).Run();
}
