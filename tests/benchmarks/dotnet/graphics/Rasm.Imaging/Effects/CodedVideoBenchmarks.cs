using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Benchmarks.Effects;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Effects")]
public class CodedVideoBenchmarks {
    private const double Rate = 24d;

    private static readonly EffectContext s_print = new(PixelExtent.Reference, Gamut.StandardRgb, DisplayDevice.Srgb);
    private readonly EffectFiles _files = EffectFiles.Create();
    private readonly EffectChain _chain = EffectCatalog.Standard.Chain(CodedVideo.Datamosh).ThrowIfFail();
    private readonly Picture _input = new Picture.Frame();

    [Params(240, 960, 3_840, 15_360)]
    public int Frame { get; init; }

    [GlobalSetup]
    public void Prepare() => Verify();

    [Benchmark]
    public EffectGraph Seek() => Graph(Frame);

    [GlobalCleanup]
    public void Verify() {
        CodedFrame shown = Coded(Seek());
        CodedFrame later = Coded(Graph(Frame + 3));
        DigestValidator.Require(nameof(Seek), shown.Number == Frame && later.Earlier(Frame).ThrowIfFail().Key == shown.Key && later.Key != shown.Key
            && later.Earlier(Frame - 1).ThrowIfFail().Key == shown.Earlier(Frame - 1).ThrowIfFail().Key);
    }

    private EffectGraph Graph(int frame)
        => _chain.Graph(_input, s_print with {
            Time = NodaTime.Duration.FromSeconds(frame / Rate),
            Shot = new Shot(Rate, static number => (UInt128)number, (_, size) => (_input, s_print with { Extent = size.IfNone(s_print.Extent) })),
        }, _files).Run();

    private static CodedFrame Coded(EffectGraph graph) {
        return Found(graph.Root);

        static CodedFrame Found(Picture picture)
            => picture switch {
                Picture.Generated { Generator: CodedFrame coded } => coded,
                Picture.InputPass pass => Found(pass.Input),
                Picture.Frame or Picture.Guide or Picture.Image or Picture.Generated or Picture.Pattern or Picture.Composited or Picture.Kernel
                    => throw new InvalidOperationException($"{picture.GetType().Name} leads to no coded frame."),
            };
    }
}
