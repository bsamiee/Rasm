using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Benchmarks.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PipelineCache")]
public class PipelineCacheBenchmarks : CacheBenchmarks {
    private const int Steps = 12;

    private static readonly string[] s_functions = [
        .. toSeq<ColorTransform>([
            new ColorTransform.Affine(Matrix4x4.Identity), new ColorTransform.Cdl(CdlStyle.FwdNoClamp, Vector3.One, Vector3.Zero, Vector3.One, 1f),
            new ColorTransform.PbrNeutral(), new ColorTransform.NegativeDesaturation(), Transfer.Gamma.Srgb.Encode,
        ]).Bind(static transform => ShaderCalls.Color(transform, new PixelPass.Frame())).Map(static dispatch => dispatch.Function)
            .Add(ShaderCalls.Premultiply.Function).Add(ShaderCalls.Unpremultiply.Function).Distinct(),
    ];

    [Benchmark]
    public long Kernel() =>
        (long)Held<PipelineCache>().Kernel(typeof(KernelDispatch).Assembly, "convolution").Map(static held => held.Value.MaxTotalThreadsPerThreadgroup).Bracket().Run();

    private protected override (IDisposable Cache, Func<long, long> Probe) Opened() =>
        new PipelineCache(MetalFixtures.Device) switch {
            var cache => (cache, key => (long)cache.Run(Chain(key)).Map(static held => held.Value.MaxTotalThreadsPerThreadgroup).Bracket().Run()),
        };

    private static Seq<string> Chain(long key) =>
        toSeq(Enumerable.Range(0, Steps).Select(step => s_functions[(int)(key / (long)double.Pow(s_functions.Length, step) % s_functions.Length)]));
}
