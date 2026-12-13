using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DispatchCase(string Name, Func<PixelPass, PixelPass> Pass, Func<PixelExtent, PixelExtent> Output, Func<FrameTextures, Vector4[], bool> Holds) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PassEncoder")]
public class PassEncoderBenchmarks : IDisposable {
    private static readonly Measurement s_histogram = new Measurement.Scope(Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail());

    private Option<FrameRing> _ring;
    private (PixelPass Pass, ulong Digest, ulong Allocated)? _rendered;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    [ParamsSource(nameof(Cases))]
    public DispatchCase Case { get; init; } = Cases().First();

    public static IEnumerable<DispatchCase> Cases() => [
        new("inline-bytes", static input => Convolved(input, 31), static extent => extent, static (_, _) => true),
        new("transient-buffer", static input => Convolved(input, 33), static extent => extent, static (_, _) => true),
        new("input-buffer", static input => new PixelPass.Measured(input, s_histogram), static extent => Statistics.Extent(s_histogram, extent),
            static (frame, bins) => bins.Aggregate(Vector4.Zero, static (sum, bin) => sum + bin) == new Vector4(frame.Read.Width * frame.Read.Height)),
    ];

    [GlobalSetup(Target = nameof(Dispatch))]
    public void Prepare() => _ring = new FrameRing(Case.Pass(new PixelPass.Frame()), MetalFixtures.Plates(Size.Extent, [261u, 262u], Case.Output(Size.Extent)), MetalFixtures.Oracle(Case.Name, Case.Holds));

    [GlobalSetup(Target = nameof(Rendered))]
    public void PrepareRendered() {
        PixelPass pass = Case.Pass(MetalFixtures.Data(Size.Extent, MetalFixtures.Plate(Size.Extent, 263u)));
        _rendered = (pass, Digest(PassEncoder.Rendered(pass, Case.Output(Size.Extent)).Run()), (ulong)MetalFixtures.Device.CurrentAllocatedSize);
    }

    [Benchmark]
    public MTLCommandBufferStatus Dispatch() => _ring.Map(static ring => ring.Submit()).IfNone(static () => throw new InvalidOperationException("Dispatch ring has not been prepared."));

    [Benchmark]
    public PixelFrame Rendered() {
        PixelFrame frame = PassEncoder.Rendered(Rendering.Pass, Case.Output(Size.Extent)).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return frame;
    }

    [GlobalCleanup(Target = nameof(Dispatch))]
    public void Verify() {
        try {
            _ = _ring.Iter(static ring => ring.Verify());
        } finally {
            Dispose();
        }
    }

    [GlobalCleanup(Target = nameof(Rendered))]
    public void VerifyRendered() {
        DigestValidator.RequireEqual("Metal.Rendered.Repeat", Rendering.Digest, Digest(Rendered()));
        DigestValidator.Require("Metal.TexturePool.NoGrowth", (ulong)MetalFixtures.Device.CurrentAllocatedSize <= Rendering.Allocated);
    }

    private (PixelPass Pass, ulong Digest, ulong Allocated) Rendering => _rendered ?? throw new InvalidOperationException("Rendered readback has not been prepared.");

    private static PixelPass Convolved(PixelPass input, int side) =>
        new PixelPass.Filtered(input, new ImageFilter.Convolution(side, side, [.. Enumerable.Repeat(1f / (side * side), side * side)], WrapMode.Clamp));

    private static ulong Digest(PixelFrame frame) => MetalFixtures.Digest(MemoryMarshal.Cast<float, Vector4>(frame.Block));

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _ = _ring.Iter(static ring => ring.Dispose());
        _ring = None;
    }
}
