using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using MetalFX;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "MetalFX")]
public class MetalFxBenchmarks : MetalFixtureBenchmarks {
    private PassEncoder? _encoder;
    private FrameTextures? _frame;
    private PixelPass? _temporalPass;

    [ParamsAllValues]
    public Resolution Output { get; init; }

    [GlobalSetup(Target = nameof(SpatialUpscale))]
    public void PrepareSpatial() {
        (PixelExtent input, PixelExtent output) = Extents();
        PixelPass pass = new PixelPass.Upscaled(new PixelPass.Frame(), output, new UpscaleMethod.Spatial(UpscaleColorMode.Hdr));
        Prepare(new(input, output, pass, ProceduralFixtures.CreateHdrPlate(input.Width, input.Height, seed: 261u)));
    }

    [GlobalSetup(Target = nameof(TemporalUpscale))]
    public void PrepareTemporal() {
        (PixelExtent input, PixelExtent output) = Extents();
        IMTLDevice device = MetalFixtures.RequireDevice();
        DigestValidator.Require("MetalFX.Temporal.DeviceSupport", MTLFXTemporalScalerDescriptor.SupportsDevice(device));
        _encoder = PassEncoder.For(device).Run();
        Vector4[] pixels = ProceduralFixtures.CreateHdrPlate(input.Width, input.Height, seed: 262u);
        _frame = new(MetalFixtures.CreateTexture(device, input, pixels), MetalFixtures.CreateTexture(device, output), []);
        PixelPass depth = MetalFixtures.DataPass([.. Enumerable.Repeat(new Vector4(0.5f, 0f, 0f, 1f), pixels.Length)], input);
        PixelPass motion = MetalFixtures.DataPass(new Vector4[pixels.Length], input);
        TemporalInputs temporal = new(new TemporalHistory(), depth, motion, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true);
        MetalFixtures.ExecuteAndWait(ProceduralFixtures.Required(_encoder), new PixelPass.Upscaled(new PixelPass.Frame(), output, new UpscaleMethod.Temporal(temporal)), ProceduralFixtures.Required(_frame));
        _temporalPass = new PixelPass.Upscaled(new PixelPass.Frame(), output, new UpscaleMethod.Temporal(temporal with { Reset = false }));
        TemporalUpscale();
        VerifyTemporal();
    }

    [Benchmark]
    public MTLCommandBufferStatus SpatialUpscale() => Fixture.Run();

    [Benchmark]
    public MTLCommandBufferStatus TemporalUpscale() =>
        MetalFixtures.ExecuteAndWait(ProceduralFixtures.Required(_encoder), ProceduralFixtures.Required(_temporalPass), ProceduralFixtures.Required(_frame));

    [GlobalCleanup(Target = nameof(SpatialUpscale))]
    public void CleanupSpatial() => VerifyAndDispose();

    [GlobalCleanup(Target = nameof(TemporalUpscale))]
    public void CleanupTemporal() {
        try {
            VerifyTemporal();
        } finally {
            Dispose();
        }
    }

    protected override void Dispose(bool disposing) {
        if (disposing && _frame is { } frame) {
            frame.Read.Dispose();
            frame.Write.Dispose();
            _frame = null;
        }
        base.Dispose(disposing);
    }

    private (PixelExtent Input, PixelExtent Output) Extents() {
        PixelExtent output = MetalFixtures.Extent(Output);
        return (PixelExtent.Validated(output.Width / 2, output.Height / 2).ThrowIfFail(), output);
    }

    private void VerifyTemporal() {
        PixelExtent output = MetalFixtures.Extent(Output);
        _ = MetalFixtures.FrameDigest(ProceduralFixtures.Required(_frame).Write, output);
    }
}
