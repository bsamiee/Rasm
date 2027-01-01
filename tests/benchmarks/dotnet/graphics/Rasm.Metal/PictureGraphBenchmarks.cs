using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PictureGraph")]
public class PictureGraphBenchmarks {
    private const int Stages = 24;

    private Picture? _pass;
    private Seq<KernelResource> _readings;
    private HashMap<UInt128, UInt128> _contents;
    private GpuSupport? _support;
    private int _expectedNodes;
    private ulong _expectedDigest;

    [Params(false, true)]
    public bool RetainsIntermediates { get; init; }

    [GlobalSetup]
    public void Prepare() {
        using MetalRenderer renderer = MetalRenderer.Default.Run();
        _support = renderer.Support;
        (_pass, _readings) = RetainsIntermediates ? RetainedLook(Stages) : (FusedChain(Stages), []);
        PictureGraph probe = Lower(_pass);
        Seq<(UInt128 Digest, Work.Supplied Supplied, bool Required)> identified = probe.Identified();
        DigestValidator.Require(nameof(Compile), identified.Count is 1 && identified[0].Required == RetainsIntermediates);
        _contents = HashMap((identified[0].Digest, UInt128.One));
        Seq<Node> compiled = probe.Compiled(_contents, static _ => None);
        _expectedNodes = compiled.Count;
        DigestValidator.Require(nameof(Compile), RetainsIntermediates ? _expectedNodes > Stages : _expectedNodes is 2);
        _expectedDigest = DigestValidator.HashSpan([.. compiled.Map(static node => node.Digest)]);
    }

    private static Picture FusedChain(int stages) {
        ColorTransform[] grades = [
            new ColorTransform.Affine(Matrix4x4.CreateScale(0.99f, 1f, 1.01f)),
            new ColorTransform.Cdl(new(1.02f, 1f, 0.98f), new(0.01f), new(1.04f), 1.05f),
            new ColorTransform.GamutCompression(GamutCompression.Reference),
        ];
        return Range(0, stages).Fold(new Picture.Frame(), (Picture input, int index) => new Picture.Transformed(input, grades[index % grades.Length]));
    }

    private static (Picture Root, Seq<KernelResource> Readings) RetainedLook(int stages) {
        EffectContext context = new(PixelExtent.Reference, Gamut.Acescg, DisplayDevice.DisplayP3) { Depth = OutputDepth.UInt8 };
        Picture root = Plates.Look(stages).Graph(new Picture.Frame(), context, EffectFiles.Create()).Run().Root;
        return (root, FramePassBenchmarks.LiveReadings(root).Reads);
    }

    [Benchmark]
    public int Compile() => Compiled().Count;

    private PictureGraph Lower(Picture root)
        => PictureGraph.Lowered(root, _readings, static source => throw new InvalidOperationException(source.ToString()), static _ => Option<Seq<scheduling_constant>>.None, DigestValidator.Required(_support)).ThrowIfFail();

    private Seq<Node> Compiled() {
        PictureGraph graph = Lower(DigestValidator.Required(_pass));
        _ = graph.Identified();
        return graph.Compiled(_contents, static _ => None);
    }

    [GlobalCleanup]
    public void Verify() {
        Seq<Node> compiled = Compiled();
        DigestValidator.RequireEqual(nameof(Compile), _expectedNodes, compiled.Count);
        DigestValidator.RequireEqual(
            nameof(Compile), _expectedDigest, DigestValidator.HashSpan([.. compiled.Map(static node => node.Digest)]));
    }
}
