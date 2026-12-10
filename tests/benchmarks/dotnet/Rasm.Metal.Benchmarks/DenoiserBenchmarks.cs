using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DenoiseWorkload {
    FullHdFast = 0,
    FullHdHigh = 1,
    UltraHdFast = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Denoiser")]
public class DenoiserBenchmarks {
    private PassEncoder? _encoder;
    private PixelPass? _pass;
    private FrameTextures[] _frames = [];
    private ulong[] _digests = [];
    private int _lastRendered;
    private int _next;

    [ParamsAllValues]
    public DenoiseWorkload Workload { get; init; }

    [GlobalSetup]
    public void PrepareAovs() {
        (PixelExtent extent, DenoiseQuality quality) = Workload switch {
            DenoiseWorkload.FullHdFast => (MetalFixtures.FullHd, DenoiseQuality.Fast),
            DenoiseWorkload.FullHdHigh => (MetalFixtures.FullHd, DenoiseQuality.High),
            DenoiseWorkload.UltraHdFast => (MetalFixtures.UltraHd, DenoiseQuality.Fast),

        };
        IMTLDevice device = MetalFixtures.RequireDevice();
        _encoder = PassEncoder.For(device).Run();
        NoisyAovBuffers first = ProceduralFixtures.CreateNoisyAovSet(extent.Width, extent.Height, seed: 231u);
        NoisyAovBuffers second = ProceduralFixtures.CreateNoisyAovSet(extent.Width, extent.Height, seed: 232u);
        FrozenDictionary<GuideRole, IMTLTexture> guides = new Dictionary<GuideRole, IMTLTexture> {
            [GuideRole.Albedo] = MetalFixtures.CreateTexture(device, extent, first.Albedo.AsSpan()),
            [GuideRole.Normal] = MetalFixtures.CreateTexture(device, extent, first.Normal.AsSpan()),
        }.ToFrozenDictionary();
        IMTLTexture output = MetalFixtures.CreateTexture(device, extent);
        _frames = [
            new(MetalFixtures.CreateTexture(device, extent, first.Color.AsSpan()), output, guides),
            new(MetalFixtures.CreateTexture(device, extent, second.Color.AsSpan()), output, guides),
        ];
        _pass = new PixelPass.Denoised(new PixelPass.Frame(),
            new DenoiseFilter.Beauty(Some(new DenoiseGuides(new PixelPass.Guide(GuideRole.Albedo), Some<PixelPass>(new PixelPass.Guide(GuideRole.Normal)), Clean: true))), quality);
        _digests = [.. _frames.Select(frame => {
            MetalFixtures.ExecuteAndWait(ProceduralFixtures.Required(_encoder), ProceduralFixtures.Required(_pass), frame);
            return VerifyOutput(frame, extent);
        })];
        DigestValidator.Require("Metal.Denoiser.DistinctInputs", _digests[0] != _digests[1]);
        _lastRendered = 1;
    }

    [IterationSetup]
    public void SelectUncachedFrame() => _next = 1 - _lastRendered;

    [Benchmark]
    public MTLCommandBufferStatus DenoiseGuidedHdr() {
        MTLCommandBufferStatus status = MetalFixtures.ExecuteAndWait(ProceduralFixtures.Required(_encoder), ProceduralFixtures.Required(_pass), _frames[_next]);
        _lastRendered = _next;
        return status;
    }

    [GlobalCleanup]
    public void Cleanup() {
        FrameTextures last = _frames[_lastRendered];
        try {
            PixelExtent extent = PixelExtent.Validated((int)last.Write.Width, (int)last.Write.Height).ThrowIfFail();
            DigestValidator.RequireEqual("Metal.Denoiser.Repeat", _digests[_lastRendered], VerifyOutput(last, extent));
        } finally {
            last.Write.Dispose();
            foreach (IMTLTexture guide in last.Guides.Values)
                guide.Dispose();
            foreach (FrameTextures frame in _frames)
                frame.Read.Dispose();
        }
    }

    private static ulong VerifyOutput(FrameTextures frame, PixelExtent extent) {
        Vector4[] pixels = MetalFixtures.Read(frame.Write, extent);
        DigestValidator.Require("Metal.Denoiser.HdrRetained", pixels[0].X > 0.5f && pixels[^1].X > 1f);
        ulong digest = MetalFixtures.FrameDigest(pixels);
        Vector4[] noisy = MetalFixtures.Read(frame.Read, extent);
        DigestValidator.Require("Metal.Denoiser.OutputChanged", digest != MetalFixtures.FrameDigest(noisy));
        DigestValidator.Require("Metal.Denoiser.NoiseReduced", NoiseVariance(pixels, extent) < NoiseVariance(noisy, extent));
        return digest;
    }

    private static double NoiseVariance(Vector4[] pixels, PixelExtent extent) {
        const int Side = 128;
        int startX = (extent.Width / 4) - (Side / 2);
        int startY = (extent.Height / 2) - (Side / 2);
        (double sum, double squares) = (0d, 0d);
        for (int y = startY; y < startY + Side; y++)
            for (int x = startX; x < startX + Side; x++) {
                double value = pixels[(y * extent.Width) + x].X;
                sum += value;
                squares += value * value;
            }
        double mean = sum / (Side * Side);
        return (squares / (Side * Side)) - (mean * mean);
    }
}
