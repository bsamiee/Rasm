using System.Numerics;
using Metal;
using MetalFX;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScalerTests(TestHost host) {
    private static readonly PixelExtent s_low = PixelExtent.Validated(64, 48).ThrowIfFail();
    private static readonly PixelExtent s_high = PixelExtent.Validated(128, 96).ThrowIfFail();

    [Fact]
    public async Task SpatialScalingCopiesAllFourQuadrantsIntoTheCallersSharedTexture() {
        IMTLDevice device = host.Device;
        Assert.True(MTLFXSpatialScalerDescriptor.SupportsDevice(device));
        Vector4 leftTop = new(1f, 0f, 0f, 1f);
        Vector4 rightTop = new(0f, 1f, 0f, 1f);
        Vector4 leftBottom = new(0f, 0f, 1f, 1f);
        Vector4 rightBottom = new(1f, 1f, 0f, 1f);
        Vector4[] colors = PixelSamples.Create(s_low.Width, s_low.Height, sample =>
            (sample.X < s_low.Width / 2, sample.Y < s_low.Height / 2) switch {
                (true, true) => leftTop,
                (false, true) => rightTop,
                (true, false) => leftBottom,
                (false, false) => rightBottom,
            });
        using IMTLTexture input = TextureSamples.Texture(device, s_low, colors);
        using IMTLTexture output = TextureSamples.Texture(device, s_high, PixelSamples.Create(s_high.Width, s_high.Height, static _ => Vector4.Zero));
        CancellationToken token = TestContext.Current.CancellationToken;
        MetalRenderer renderer = await MetalRenderer.For(device).RunAsync(token);
        PixelPass spatial = new PixelPass.Upscaled(new PixelPass.Frame(), s_high, new UpscaleMethod.Spatial(UpscaleColorMode.Linear));

        using MPSCommandBuffer command = await renderer.Encode(spatial, new FrameTextures(input, output, [])).RunAsync(token);
        _ = await MetalRenderer.Completed(command).RunAsync(token);
        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Vector4[] actual = TextureSamples.Read(output);
        Vector4[] interiors = [
            actual[s_high.Width * (s_high.Height / 4) + s_high.Width / 4],
            actual[s_high.Width * (s_high.Height / 4) + s_high.Width * 3 / 4],
            actual[s_high.Width * (s_high.Height * 3 / 4) + s_high.Width / 4],
            actual[s_high.Width * (s_high.Height * 3 / 4) + s_high.Width * 3 / 4],
        ];
        Expect.Close([leftTop, rightTop, leftBottom, rightBottom], interiors, 0.03f);
    }

    private static PixelPass Plane(PixelExtent extent, Vector4 value) => TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => value), extent).Opaque;

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ResettingAUsedTemporalHistoryProducesTheSamePixelsAsAFreshHistory(bool denoised) {
        Assert.True(denoised ? MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(host.Device) : MTLFXTemporalScalerDescriptor.SupportsDevice(host.Device));
        PixelPass depth = Plane(s_low, new(0.5f, 0.5f, 0.5f, 1f));
        PixelPass motion = Plane(s_low, new(0f, 0f, 0f, 1f));
        PixelPass prior = Plane(s_low, new(0.75f, 0.5f, 0.25f, 1f));
        PixelPass current = TextureSamples.Pass(PixelSamples.Create(s_low.Width, s_low.Height, sample =>
            sample.X < s_low.Width / 2 ? new(0.5f, 0.25f, 0.625f, 1f) : new(0.625f, 0.375f, 0.5f, 1f)), s_low).Opaque;
        PixelPass exposure = Plane(PixelExtent.Validated(1, 1).ThrowIfFail(), Vector4.One);
        TemporalDenoiseGuides guides = new(current, motion, Plane(s_low, new(0f, 0f, 1f, 1f)), depth, Matrix4x4.Identity, Matrix4x4.Identity);
        TemporalInputs inputs = new(new TemporalHistory(), depth, motion, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true) { Exposure = Some(exposure) };
        CancellationToken token = TestContext.Current.CancellationToken;
        IO<PixelFrame> Render(PixelPass color, TemporalInputs history)
            => MetalRenderer.Rendered(new PixelPass.Upscaled(color, s_high, denoised
                ? new UpscaleMethod.TemporalDenoised(history, guides)
                : new UpscaleMethod.Temporal(history)), s_high);
        _ = await Render(prior, inputs).RunAsync(token);
        _ = await Render(prior, inputs with { Reset = false }).RunAsync(token);

        PixelFrame reset = await Render(current, inputs).RunAsync(token);

        PixelFrame fresh = await Render(current, inputs with { History = new TemporalHistory() }).RunAsync(token);
        Expect.Close(fresh.Block, reset.Block, 0.025f);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ATransposedTemporalGuideIsRefusedEvenWhenItsPixelCountMatches(bool wrongDepth) {
        PixelPass depth = Plane(wrongDepth ? s_low.Transposed : s_low, new(0.5f, 0.5f, 0.5f, 1f));
        PixelPass motion = Plane(wrongDepth ? s_low : s_low.Transposed, new(0f, 0f, 0f, 1f));
        PixelPass color = Plane(s_low, new(0.5f, 0.25f, 0.75f, 1f));
        TemporalInputs inputs = new(new TemporalHistory(), depth, motion, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true);
        PixelPass temporal = new PixelPass.Upscaled(color, s_high, new UpscaleMethod.Temporal(inputs));

        await Expect.FailReasonAsync(MetalRenderer.Rendered(temporal, s_high), MetalReason.Mismatch);
    }

    [Fact]
    public async Task ATemporalScaleIsAcceptedUpToTheDeviceMaximumAndRefusedPastEitherDeviceLimit() {
        Assert.True(MTLFXTemporalScalerDescriptor.SupportsDevice(host.Device));
        float least = MTLFXTemporalScalerDescriptor.GetSupportedInputContentMinScale(host.Device);
        int most = (int)float.Floor(MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(host.Device));
        PixelExtent widest = PixelExtent.Validated(s_low.Width * most, s_low.Height * most).ThrowIfFail();
        PixelExtent wider = PixelExtent.Validated(s_low.Width * (most + 1), s_low.Height * most).ThrowIfFail();
        PixelExtent narrower = PixelExtent.Validated((int)float.Ceiling(s_low.Width * least) - 1, (int)float.Ceiling(s_low.Height * least) - 1).ThrowIfFail();
        Vector4 teal = new(0.25f, 0.75f, 0.5f, 1f);
        PixelPass depth = Plane(s_low, new(0.5f, 0.5f, 0.5f, 1f));
        PixelPass motion = Plane(s_low, new(0f, 0f, 0f, 1f));
        TemporalInputs inputs = new(new TemporalHistory(), depth, motion, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true) {
            Exposure = Some(Plane(PixelExtent.Validated(1, 1).ThrowIfFail(), Vector4.One)),
        };
        IO<PixelFrame> Rendered(PixelExtent output) => MetalRenderer.Rendered(new PixelPass.Upscaled(Plane(s_low, teal), output, new UpscaleMethod.Temporal(inputs)), output);

        PixelFrame accepted = await Rendered(widest).RunAsync(TestContext.Current.CancellationToken);

        Expect.Close(teal, accepted.View.Span[widest.Height / 2, widest.Width / 2], 0.03f);
        await Expect.FailReasonAsync(Rendered(wider), ImagingReason.Range);
        await Expect.FailReasonAsync(Rendered(narrower), ImagingReason.Range);
    }
}
