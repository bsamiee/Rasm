using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalFX;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Frames;
using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class ScalerCoreImagePresenterTests(TestHost host, ViewportTarget viewport) : IClassFixture<ViewportTarget> {
    private static readonly PixelExtent s_low = PixelExtent.Validated(64, 48).ThrowIfFail();
    private static readonly PixelExtent s_high = PixelExtent.Validated(128, 96).ThrowIfFail();

    [Fact]
    public async Task SpatialScalingCopiesAllFourQuadrantsIntoTheCallersSharedTexture() {
        IMTLDevice device = host.Device;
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
        using IMTLTexture input = PassEncoderTests.Texture(device, s_low, colors);
        using IMTLTexture output = PassEncoderTests.Texture(device, s_high, PixelSamples.Create(s_high.Width, s_high.Height, static _ => Vector4.Zero));
        CancellationToken token = TestContext.Current.CancellationToken;
        PassEncoder encoder = await PassEncoder.For(device).RunAsync(token);
        PixelPass spatial = new PixelPass.Upscaled(new PixelPass.Frame(), s_high, new UpscaleMethod.Spatial(UpscaleColorMode.Linear));
        bool supported = MTLFXSpatialScalerDescriptor.SupportsDevice(device);

        Fin<MPSCommandBuffer> encoded = await Expect.RunSafeAsync(encoder.Encode(spatial, new FrameTextures(input, output, [])));

        encoded.Match(
            Succ: command => {
                using (command) {
                    Assert.True(supported);
                    command.Commit();
                    command.WaitUntilCompleted();
                    Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
                    Vector4[] actual = PassEncoderTests.Read(output, s_high);
                    Vector4[] interiors = [
                        actual[s_high.Width * (s_high.Height / 4) + s_high.Width / 4],
                        actual[s_high.Width * (s_high.Height / 4) + s_high.Width * 3 / 4],
                        actual[s_high.Width * (s_high.Height * 3 / 4) + s_high.Width / 4],
                        actual[s_high.Width * (s_high.Height * 3 / 4) + s_high.Width * 3 / 4],
                    ];
                    Expect.Close([leftTop, rightTop, leftBottom, rightBottom], interiors, 0.03f);
                }
                return unit;
            },
            Fail: failure => {
                Assert.False(supported, failure.ToString());
                _ = Expect.FailedReason(encoded, MetalReason.Missing);
                return unit;
            });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ResettingAUsedTemporalHistoryProducesTheSamePixelsAsAFreshHistory(bool denoised) {
        PixelPass depth = Plane(s_low, new(0.5f, 0.5f, 0.5f, 1f));
        PixelPass motion = Plane(s_low, new(0f, 0f, 0f, 1f));
        PixelPass prior = Plane(s_low, new(0.75f, 0.5f, 0.25f, 1f));
        PixelPass current = PassEncoderTests.Data(PixelSamples.Create(s_low.Width, s_low.Height, sample =>
            sample.X < s_low.Width / 2 ? new(0.5f, 0.25f, 0.625f, 1f) : new(0.625f, 0.375f, 0.5f, 1f)), s_low).Opaque;
        PixelPass exposure = Plane(PixelExtent.Validated(1, 1).ThrowIfFail(), Vector4.One);
        TemporalDenoiseGuides guides = new(current, motion, Plane(s_low, new(0f, 0f, 1f, 1f)), depth, Matrix4x4.Identity, Matrix4x4.Identity);
        TemporalInputs inputs = new(new TemporalHistory(), depth, motion, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true) { Exposure = Some(exposure) };
        bool supported = denoised ? MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(host.Device) : MTLFXTemporalScalerDescriptor.SupportsDevice(host.Device);

        await (supported ? CompareResetAsync() : RefusedAsync());

        IO<PixelFrame> Render(PixelPass color, TemporalInputs history)
            => PassEncoder.Rendered(new PixelPass.Upscaled(color, s_high, denoised
                ? new UpscaleMethod.TemporalDenoised(history, guides)
                : new UpscaleMethod.Temporal(history)), s_high);

        async Task CompareResetAsync() {
            CancellationToken token = TestContext.Current.CancellationToken;
            _ = await Render(prior, inputs).RunAsync(token);
            _ = await Render(prior, inputs with { Reset = false }).RunAsync(token);

            PixelFrame reset = await Render(current, inputs).RunAsync(token);

            PixelFrame fresh = await Render(current, inputs with { History = new TemporalHistory() }).RunAsync(token);
            Expect.Close(fresh.Block, reset.Block, 0.025f);
        }

        async Task RefusedAsync() => await Expect.FailReasonAsync(Render(prior, inputs), MetalReason.Missing);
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

        await Expect.FailReasonAsync(PassEncoder.Rendered(temporal, s_high), MetalReason.Mismatch);
    }

    [Fact]
    public async Task ATemporalScaleOutsideTheDeviceRangeIsRefused() {
        bool supported = MTLFXTemporalScalerDescriptor.SupportsDevice(host.Device);
        PixelExtent output = supported
            ? PixelExtent.Validated(s_low.Width * ((int)float.Floor(MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(host.Device)) + 1), s_low.Height).ThrowIfFail()
            : s_high;
        PixelPass depth = Plane(s_low, new(0.5f, 0.5f, 0.5f, 1f));
        PixelPass motion = Plane(s_low, new(0f, 0f, 0f, 1f));
        TemporalInputs inputs = new(new TemporalHistory(), depth, motion, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true);
        PixelPass pass = new PixelPass.Upscaled(Plane(s_low, new(0.25f, 0.75f, 0.5f, 1f)), output, new UpscaleMethod.Temporal(inputs));

        IO<PixelFrame> rendered = PassEncoder.Rendered(pass, output);
        await (supported ? (Task)Expect.FailReasonAsync(rendered, ImagingReason.Range) : Expect.FailReasonAsync(rendered, MetalReason.Missing));
    }

    [Fact]
    public async Task PaletteMappingReturnsTheNearestSwatchForEachPosition() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Vector4 aubergine = new(0.25f, 0f, 0.75f, 1f);
        Vector4 ochre = new(0.75f, 0.5f, 0.125f, 1f);
        PixelPass palette = PassEncoderTests.Data([aubergine, ochre], PixelExtent.Validated(2, 1).ThrowIfFail()).Opaque;
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static sample =>
            sample.X < sample.Y + 1 ? new(0.1875f, 0.0625f, 0.625f, 1f) : new(0.625f, 0.4375f, 0.25f, 1f));
        PixelPass color = PassEncoderTests.Data(pixels, extent).Opaque;
        PixelPass mapped = new PixelPass.Quantized(color, new QuantizationScheme.Palette(new PaletteSource.Mapped(palette), Dither.Off, 1f));

        PixelFrame actual = await PassEncoder.Rendered(mapped, extent).RunAsync(TestContext.Current.CancellationToken);

        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, sample => sample.X < sample.Y + 1 ? aubergine : ochre);
        Expect.Close(expected, MemoryMarshal.Cast<float, Vector4>(actual.Block), 0.01f);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(130)]
    public async Task PaletteReductionUsesNoMoreSwatchesThanItsBudget(int swatches) {
        PixelExtent extent = PixelExtent.Validated(64, 16).ThrowIfFail();
        PixelPass source = PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, sample =>
            new(sample.X / (float)extent.Width, sample.Y / (float)extent.Height, (sample.X + sample.Y) / (float)(extent.Width + extent.Height), 1f)), extent).Opaque;
        PixelPass reduced = new PixelPass.Quantized(source, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(swatches)), Dither.Off, 1f));

        PixelFrame actual = await PassEncoder.Rendered(reduced, extent).RunAsync(TestContext.Current.CancellationToken);

        Assert.InRange(MemoryMarshal.Cast<float, Vector4>(actual.Block).ToArray().Distinct().Count(), 2, swatches);
    }

    [Fact]
    public async Task ABlankCharacterOwnsAnEmptyTileBeforeTheFollowingGlyph() {
        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated(" I", GlyphFont.Helvetica.Key, 16d).ThrowIfFail();

        PixelFrame atlas = await PassEncoder.Rendered(new PixelPass.Generated(glyphs.Extent, glyphs), glyphs.Extent).RunAsync(TestContext.Current.CancellationToken);

        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(atlas.Block).ToArray();
        Assert.All(pixels.Where((_, index) => index % glyphs.Extent.Width < glyphs.Side), static pixel => Assert.Equal(Vector4.Zero, pixel));
        Assert.Contains(pixels.Where((_, index) => index % glyphs.Extent.Width >= glyphs.Side), static pixel => pixel.W > 0.5f);
    }

    [Fact]
    public async Task AGlyphAtlasRejectsADestinationThatEndsInsideACell() {
        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated("AB", GlyphFont.Helvetica.Key, 16d).ThrowIfFail();
        PixelExtent cropped = PixelExtent.Validated(glyphs.Extent.Width - 1, glyphs.Extent.Height).ThrowIfFail();

        await Expect.FailReasonAsync(PassEncoder.Rendered(new PixelPass.Generated(cropped, glyphs), cropped), MetalReason.Mismatch);
    }

    [Fact]
    public void VerticalFlipMovesTheImageThroughAFixedViewportClip() {
        PixelExtent extent = viewport.Extent;
        Vector4 green = new(0f, 1f, 0f, 1f);
        Vector4[] colors = PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.Y < extent.Height / 2 ? new(1f, 0f, 0f, 1f) : new(0f, 0f, 1f, 1f));
        using IMTLTexture source = PassEncoderTests.Texture(host.Device, extent, colors);
        UnitRect topHalf = new(UnitPoint.Start, UnitPoint.Trailing);

        Vector4[] actual = viewport.Render(green, None, MTLCompareFunction.Always, blend: true,
            (presenter, encoder, target) => presenter.Draw(encoder, target, source, opacity: 0.5f, flipY: true, clip: Some(topHalf)).ThrowIfFail());

        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.Y < extent.Height / 2 ? new(0f, 0.5f, 0.5f, 1f) : green);
        Expect.Close(expected, actual, 0.005f);
    }

    [Theory]
    [InlineData(MTLCompareFunction.LessEqual, 0.5f, true)]
    [InlineData(MTLCompareFunction.LessEqual, 0.75f, false)]
    [InlineData(MTLCompareFunction.GreaterEqual, 0.75f, true)]
    [InlineData(MTLCompareFunction.GreaterEqual, 0.25f, false)]
    public void TheSceneDepthComparisonDecidesWhetherASheetIsVisible(MTLCompareFunction comparison, float sheetDepth, bool visible) {
        PixelExtent extent = viewport.Extent;
        using IMTLTexture sheet = PassEncoderTests.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One));
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        ProjectedFrame frame = new(Matrix4x4.CreateScale(1f, 1f, -1f), camera, sheetDepth, Columns: 1, Rows: 1, SilhouetteThreshold: 0.1f);

        Vector4[] actual = viewport.Render(Vector4.Zero, Some(0.5d), comparison, blend: false,
            (presenter, encoder, target) => presenter.DrawProjected(encoder, target, sheet, None, frame).ThrowIfFail());

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }

    [Fact]
    public void ProjectedSheetsInFrontOfTheSceneBlendInDrawingOrder() {
        PixelExtent extent = viewport.Extent;
        using IMTLTexture first = PassEncoderTests.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => new(1f, 0f, 0f, 1f)));
        using IMTLTexture second = PassEncoderTests.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => new(0f, 0f, 1f, 1f)));
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        ProjectedFrame frame = new(Matrix4x4.CreateScale(1f, 1f, -1f), camera, 0.25f, Columns: 1, Rows: 1, SilhouetteThreshold: 0.1f);

        Vector4[] actual = viewport.Render(Vector4.Zero, Some(0.75d), MTLCompareFunction.LessEqual, blend: true, (presenter, encoder, target) => {
            _ = presenter.DrawProjected(encoder, target, first, None, frame, opacity: 0.5f).ThrowIfFail();
            _ = presenter.DrawProjected(encoder, target, second, None, frame with { SheetDepth = 0.5f }, opacity: 0.5f).ThrowIfFail();
        });

        Vector4 blended = new(0.25f, 0f, 0.5f, 0.75f);
        Expect.Close(PixelSamples.Create(extent.Width, extent.Height, _ => blended), actual, 0.005f);
    }

    [Theory]
    [InlineData(float.NaN, false)]
    [InlineData(0f, false)]
    [InlineData(0.5f, false)]
    [InlineData(0.25f, true)]
    public void AProjectedCellIsDrawnOnlyAcrossContinuousPositiveDepth(float lowerDepth, bool visible) {
        PixelExtent extent = viewport.Extent;
        using IMTLTexture sheet = PassEncoderTests.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One));
        using IMTLTexture depths = PassEncoderTests.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height,
            sample => new Vector4(sample.Y < extent.Height / 2 ? 0.25f : lowerDepth)));
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        ProjectedFrame frame = new(Matrix4x4.CreateScale(1f, 1f, -1f), camera, 0.25f, Columns: 1, Rows: 1, SilhouetteThreshold: 0.1f);

        Vector4[] actual = viewport.Render(Vector4.Zero, Some(0.75d), MTLCompareFunction.LessEqual, blend: false,
            (presenter, encoder, target) => presenter.DrawProjected(encoder, target, sheet, Some(depths), frame).ThrowIfFail());

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }

    private static PixelPass Plane(PixelExtent extent, Vector4 value)
        => PassEncoderTests.Data(PixelSamples.Create(extent.Width, extent.Height, _ => value), extent).Opaque;
}

public sealed class ViewportTarget(TestHost host) : IDisposable {
    private readonly ViewportPresenter _presenter = new(host.Device);
    private readonly IMTLCommandQueue _queue = host.Device.CreateCommandQueue() ?? throw new InvalidOperationException(nameof(IMTLDevice.CreateCommandQueue));

    public PixelExtent Extent { get; } = PixelExtent.Validated(8, 8).ThrowIfFail();

    public Vector4[] Render(Vector4 clear, Option<double> sceneDepth, MTLCompareFunction depthCompare, bool blend, Action<ViewportPresenter, IMTLRenderCommandEncoder, PresentTarget> draw) {
        using IMTLTexture color = Target(MTLPixelFormat.RGBA32Float, MTLStorageMode.Shared);
        using IMTLTexture? depth = sceneDepth.IsSome ? Target(MTLPixelFormat.Depth32Float, MTLStorageMode.Private) : null;
        using IMTLCommandBuffer? command = _queue.CommandBuffer();
        Assert.NotNull(command);
        using MTLRenderPassDescriptor pass = new();
        pass.ColorAttachments[0].Texture = color;
        pass.ColorAttachments[0].LoadAction = MTLLoadAction.Clear;
        pass.ColorAttachments[0].StoreAction = MTLStoreAction.Store;
        pass.ColorAttachments[0].ClearColor = new MTLClearColor(clear.X, clear.Y, clear.Z, clear.W);
        sceneDepth.Iter(distance => {
            pass.DepthAttachment.Texture = depth;
            pass.DepthAttachment.LoadAction = MTLLoadAction.Clear;
            pass.DepthAttachment.ClearDepth = distance;
        });
        PresentTarget target = new(color.PixelFormat, MTLPixelFormat.Invalid, depth?.PixelFormat ?? MTLPixelFormat.Invalid, MTLPixelFormat.Invalid, 1, blend, depthCompare);
        using IMTLRenderCommandEncoder? encoder = command.CreateRenderCommandEncoder(pass);
        Assert.NotNull(encoder);
        draw(_presenter, encoder, target);
        encoder.EndEncoding();
        command.Commit();
        command.WaitUntilCompleted();
        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        return PassEncoderTests.Read(color, Extent);
    }

    public void Dispose() {
        _presenter.Dispose();
        _queue.Dispose();
    }

    private IMTLTexture Target(MTLPixelFormat format, MTLStorageMode storage) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(format, (nuint)Extent.Width, (nuint)Extent.Height, mipmapped: false);
        descriptor.StorageMode = storage;
        descriptor.Usage = MTLTextureUsage.RenderTarget;
        return host.Device.CreateTexture(descriptor) ?? throw new InvalidOperationException(nameof(IMTLDevice.CreateTexture));
    }
}
