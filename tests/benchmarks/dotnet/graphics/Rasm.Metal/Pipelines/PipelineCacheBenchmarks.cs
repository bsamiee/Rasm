using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PipelineCache")]
public class PipelineCacheBenchmarks : CacheBenchmarks {
    private static readonly Seq<ColorTransform> s_grade = [
        new ColorTransform.Affine(Matrix4x4.CreateScale(1.05f, 1f, 0.95f)),
        new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.02f), new(0.02f), new(1.08f), 1.1f),
        new ColorTransform.PbrNeutral(),
        new ColorTransform.NegativeDesaturation(),
        Transfer.Gamma.Srgb.Encode,
        Transfer.Gamma.Srgb.Decode,
    ];

    private static readonly PixelPass s_kernel = new PixelPass.Filtered(new PixelPass.Frame(),
        new ImageFilter.Convolution(3, 3, [0f, -1f, 0f, -1f, 5f, -1f, 0f, -1f, 0f], WrapMode.Clamp));

    [Benchmark]
    public MTLCommandBufferStatus Kernel() => Submitted(PassEncoder.For(MetalFixtures.Device).Run(), s_kernel);

    private protected override PixelPass Transform(PixelPass input)
        => (s_grade + s_grade).Fold(input, static (pass, step) => new PixelPass.Point(pass, step));
}
