using System.Diagnostics;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks;

[BenchmarkCategory("Metal", "Readback", CpuCounterDiagnoser.ProcessCounters)]
public class FramePixelsBenchmarks {
    private readonly PixelPass _grade = new PixelPass.Frame().Exposed(1f);
    private FramePixels? _frame;
    private PassEncoder? _encoder;
    private ulong _expected;

    [Params(1, 2)]
    public int Scale { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = PixelExtent.Validated(PixelExtent.Reference.Width * Scale, PixelExtent.Reference.Height * Scale).ThrowIfFail();
        Vector4[] plate = PlateFixtures.CreateHdrPlate(extent.Width, extent.Height);
        _frame = new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight), PixelSamples.Fill(plate));
        _encoder = PassEncoder.For(MTLDevice.SystemDefault ?? throw new PlatformNotSupportedException(nameof(MTLDevice.SystemDefault))).Run();
        try {
            PixelFrame exposed = ReadCachedGrade();
            DigestValidator.RequireEqual(nameof(ReadCachedGrade), extent, exposed.Size);
            ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(exposed.Block);
            DigestValidator.RequireFiniteInRange(nameof(ReadCachedGrade), Vector3.Distance(pixels[0].AsVector3(), plate[0].AsVector3() * (2f * plate[0].W)), 0d, 1e-5d);
            _expected = PlateFixtures.HashPixels(nameof(ReadCachedGrade), pixels);
            RequireHit();
        } catch {
            _encoder.Dispose();
            throw;
        }
    }

    [Benchmark]
    public PixelFrame ReadCachedGrade() {
        PixelFrame read = PassEncoder.Rendered(_grade, DigestValidator.Required(_frame)).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return read;
    }

    [GlobalCleanup]
    public void Verify() {
        using PassEncoder encoder = DigestValidator.Required(_encoder);
        RequireHit();
    }

    private void RequireHit() {
        int stages = 0;
        using ActivityListener listener = new() {
            ShouldListenTo = static source => source.Name == PassEncoder.InstrumentationName,
            Sample = static (ref ActivityCreationOptions<ActivityContext> _) => ActivitySamplingResult.AllData,
            ActivityStopped = activity => Volatile.Write(ref stages, (int?)activity.GetTagItem("metal.stages") ?? 0),
        };
        ActivitySource.AddActivityListener(listener);
        DigestValidator.RequireEqual(nameof(ReadCachedGrade), _expected, DigestValidator.HashSpan(ReadCachedGrade().Block));
        DigestValidator.RequireEqual(nameof(ReadCachedGrade), 1, Volatile.Read(ref stages));
    }
}
