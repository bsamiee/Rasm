using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Shading;
using Rasm.Metal.Frames;
using Rasm.Metal.Reconstruction;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Reconstruction;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScalerTests(TestHost host) {
    private static readonly PixelExtent s_low = PixelExtent.Validated(64, 48).ThrowIfFail();
    private static readonly PixelExtent s_high = PixelExtent.Validated(128, 96).ThrowIfFail();

    [Fact]
    public async Task SpatialScalingCopiesAllFourQuadrantsIntoTheCallersSharedTexture() {
        IMTLDevice device = host.Device;
        Assert.True(TestHost.Renderer.Support.SpatialScaling.IsSome);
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
        Picture spatial = new Picture.Reconstructed(new Picture.Frame(), s_high, new ViewReconstruction.Spatial(UpscaleColorMode.Linear));

        _ = await TestHost.Drawn(spatial, new FrameTextures(input, output, [])).RunAsync(token);
        Vector4[] actual = TextureSamples.Read(output);
        Vector4[] interiors = [
            actual[s_high.Width * (s_high.Height / 4) + s_high.Width / 4],
            actual[s_high.Width * (s_high.Height / 4) + s_high.Width * 3 / 4],
            actual[s_high.Width * (s_high.Height * 3 / 4) + s_high.Width / 4],
            actual[s_high.Width * (s_high.Height * 3 / 4) + s_high.Width * 3 / 4],
        ];
        Expect.Close([leftTop, rightTop, leftBottom, rightBottom], interiors, 0.03f);
    }

    private static Picture Plane(PixelExtent extent, Vector4 value) => TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => value), extent).Opaque;

    private static ViewReconstruction.Temporal Still() => new(Plane(s_low, new(0.5f, 0.5f, 0.5f, 1f)), Plane(s_low, new(0f, 0f, 0f, 1f)), new shading_camera_view {
        camera = new shading_camera_pose { view_to_world = Matrix4x4.Identity, lens = new shading_camera_lens { kind = shading_camera_projection.rectilinear, size = new Vector2(2f) } },
        depth = new shading_camera_depth { scale = 10f, reciprocal = 1u },
    }) {
        Exposure = Some(Plane(PixelExtent.Validated(1, 1).ThrowIfFail(), Vector4.One)),
    };

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ACutStartsAHeldHistoryAnew(bool denoised) {
        GpuSupport support = TestHost.Renderer.Support;
        Assert.True((denoised ? support.DenoisedScaling : support.TemporalScaling).IsSome);
        CancellationToken token = TestContext.Current.CancellationToken;
        Picture prior = Plane(s_low, new(0.75f, 0.5f, 0.25f, 1f));
        Picture current = TextureSamples.Pass(PixelSamples.Create(s_low.Width, s_low.Height, sample =>
            sample.X < s_low.Width / 2 ? new(0.5f, 0.25f, 0.625f, 1f) : new(0.625f, 0.375f, 0.5f, 1f)), s_low).Opaque;
        ViewReconstruction.Temporal still = Still();
        Option<TemporalDenoiseGuides> guides = denoised
            ? Some(new TemporalDenoiseGuides(current, still.Motion, Plane(s_low, new(0f, 0f, 1f, 1f)), still.Depth))
            : None;
        using IMTLTexture input = TextureSamples.Texture(host.Device, s_low, PixelSamples.Create(s_low.Width, s_low.Height, static _ => Vector4.Zero));
        using IMTLTexture output = TextureSamples.Texture(host.Device, s_high, PixelSamples.Create(s_high.Width, s_high.Height, static _ => Vector4.Zero));
        using TemporalHistory held = new();
        using TemporalHistory fresh = new();
        async Task<Vector4[]> DrawnAsync(Picture color, TemporalHistory history, bool cut) {
            _ = await TestHost.Drawn(new Picture.Reconstructed(color, s_high, still with { Guides = guides }),
                new FrameTextures(input, output, []) { History = Some(history), Reset = cut }).RunAsync(token);
            return TextureSamples.Read(output);
        }

        _ = await DrawnAsync(prior, held, cut: false);
        _ = await DrawnAsync(prior, held, cut: false);

        Vector4[] afterCut = await DrawnAsync(current, held, cut: true);

        Expect.Close(await DrawnAsync(current, fresh, cut: false), afterCut, 0.025f);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ATransposedTemporalGuideIsRefusedEvenWhenItsPixelCountMatches(bool wrongDepth) {
        ViewReconstruction.Temporal still = Still();
        Picture turned = Plane(s_low.Transposed, new(0f, 0f, 0f, 1f));
        Picture temporal = new Picture.Reconstructed(Plane(s_low, new(0.5f, 0.25f, 0.75f, 1f)), s_high, wrongDepth ? still with { Depth = turned } : still with { Motion = turned });

        Fault<MetalReason> refused = await Expect.FailReasonAsync(TestHost.Renderer.Rendered(temporal, s_high), MetalReason.Invalid);

        Assert.Contains(wrongDepth ? "depth" : "motion", $"{refused.Subject}", StringComparison.Ordinal);
    }

    [Fact]
    public async Task ATemporalScaleIsAcceptedUpToTheDeviceMaximumAndRefusedPastEitherDeviceLimit() {
        (float least, float greatest) = TestHost.Renderer.Support.TemporalScaling.IfNone(static () => throw new InvalidOperationException(nameof(GpuSupport.TemporalScaling)));
        int most = (int)float.Floor(greatest);
        PixelExtent widest = PixelExtent.Validated(s_low.Width * most, s_low.Height * most).ThrowIfFail();
        PixelExtent wider = PixelExtent.Validated(s_low.Width * (most + 1), s_low.Height * most).ThrowIfFail();
        PixelExtent narrower = PixelExtent.Validated((int)float.Ceiling(s_low.Width * least) - 1, (int)float.Ceiling(s_low.Height * least) - 1).ThrowIfFail();
        Vector4 teal = new(0.25f, 0.75f, 0.5f, 1f);
        ViewReconstruction.Temporal still = Still();
        IO<PixelFrame> Rendered(PixelExtent output) => TestHost.Renderer.Rendered(new Picture.Reconstructed(Plane(s_low, teal), output, still), output);

        PixelFrame accepted = await Rendered(widest).RunAsync(TestContext.Current.CancellationToken);

        Expect.Close(teal, accepted.View.Span[widest.Height / 2, widest.Width / 2], 0.03f);
        Assert.Contains("output", $"{(await Expect.FailReasonAsync(Rendered(wider), MetalReason.Invalid)).Subject}", StringComparison.Ordinal);
        Assert.Contains("output", $"{(await Expect.FailReasonAsync(Rendered(narrower), MetalReason.Invalid)).Subject}", StringComparison.Ordinal);
    }
}
