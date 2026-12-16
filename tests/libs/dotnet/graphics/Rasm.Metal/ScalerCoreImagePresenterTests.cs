using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalFX;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Frames;
using Rasm.UI.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScalerCoreImagePresenterTests {

    // --- [METALFX_SCALERS]

    [Fact]
    public void MetalFxSpatialTemporalAndTemporalDenoisedScaleCleanlyAndValidateBounds() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        PixelExtent low = PixelExtent.Validated(64, 64).ThrowIfFail();
        PixelExtent high = PixelExtent.Validated(128, 128).ThrowIfFail();
        int pixels = low.Width * low.Height;
        Vector4[] color = [.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), pixels)];
        Vector4[] zeros = [.. Enumerable.Repeat(new Vector4(0f, 0f, 0f, 1f), pixels)];
        Vector4[] depth = [.. Enumerable.Repeat(new Vector4(0.5f, 0.5f, 0.5f, 1f), pixels)];
        Vector4[] normal = [.. Enumerable.Repeat(new Vector4(0f, 0f, 1f, 1f), pixels)];
        PixelPass colorPass = PassEncoderTests.Data(color, low).Opaque;

        UpscaleMethod.Spatial spatialMode = new(UpscaleColorMode.Linear);
        PixelPass spatialPass = new PixelPass.Upscaled(colorPass, high, spatialMode);
        IO<PixelFrame> spatialResult = PassEncoder.Rendered(spatialPass, high);
        Scaled(MTLFXSpatialScalerDescriptor.SupportsDevice(device), spatialResult, spatial => {
            CheckSpatial(spatial);
            toSeq(Range(1, 2)).Iter(_ => CheckSpatial(spatialResult.Run()));

            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture source = PassEncoderTests.Texture(device, low, color);
            using IMTLTexture shared = RenderTarget(device, high);
            PixelPass boundSpatialPass = new PixelPass.Upscaled(new PixelPass.Frame(), high, spatialMode);
            using MPSCommandBuffer command = encoder.Encode(boundSpatialPass, new FrameTextures(source, shared, [])).Run();
            command.Commit();
            command.WaitUntilCompleted();
            Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
            Assert.All(PassEncoderTests.Read(shared, high), pixel => Assert.InRange(Vector4.Distance(pixel, color[0]), 0f, 5e-2f));

            void CheckSpatial(PixelFrame frame) {
                Assert.Equal(high, frame.Extent);
                Assert.Equal(0.5f, frame.View.Span[high.Height / 2, high.Width / 2].X, 5e-2f);
            }
        });

        TemporalHistory history = new();
        PixelPass exposure = PassEncoderTests.Data([Vector4.One], PixelExtent.Validated(1, 1).ThrowIfFail()).Opaque;
        TemporalInputs inputs = new(history, PassEncoderTests.Data(depth, low).Opaque, PassEncoderTests.Data(zeros, low).Opaque, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true) {
            Exposure = Some(exposure),
        };
        IO<PixelFrame> temporalResult = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Temporal(inputs)), high);
        Scaled(MTLFXTemporalScalerDescriptor.SupportsDevice(device), temporalResult, temporal => {
            CheckTemporal(temporal);

            int excessiveScale = (int)float.Floor(MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(device)) + 1;
            PixelExtent huge = PixelExtent.Validated(low.Width * excessiveScale, low.Height * excessiveScale).ThrowIfFail();
            Expect.FailedReason(PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, huge, new UpscaleMethod.Temporal(inputs)), huge).RunSafe(), ImagingReason.Range);
        });

        TemporalDenoiseGuides guides = new(colorPass, PassEncoderTests.Data(zeros, low).Opaque, PassEncoderTests.Data(normal, low).Opaque, PassEncoderTests.Data(depth, low).Opaque, Matrix4x4.Identity, Matrix4x4.Identity);
        IO<PixelFrame> denoisedResult = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.TemporalDenoised(inputs with { History = new TemporalHistory() }, guides)), high);
        Scaled(MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device), denoisedResult, CheckTemporal);

        PixelExtent mismatched = PixelExtent.Validated(32, 32).ThrowIfFail();
        TemporalInputs badGuide = inputs with { Depth = PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.One, 32 * 32)], mismatched).Opaque };
        Expect.FailedReason(PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Temporal(badGuide)), high).RunSafe(), MetalReason.Mismatch);

        void CheckTemporal(PixelFrame frame) {
            Assert.Equal(high, frame.Extent);
            Assert.True(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(frame.View.Span[high.Height / 2, high.Width / 2])));
        }

        static void Scaled(bool supported, IO<PixelFrame> render, Action<PixelFrame> verify) {
            Fin<PixelFrame> result = render.RunSafe();
            result.Match(
                Succ: frame => {
                    Assert.True(supported, "MetalFX rendered on a device that reports no support");
                    verify(frame);
                },
                Fail: error => {
                    Assert.False(supported, error.ToString());
                    Expect.FailedReason(result, MetalReason.Missing);
                });
        }
    }

    // --- [CORE_IMAGE]

    [Fact]
    public async Task CoreImagePaletteAndGlyphsPreserveColorsAndRenderNonemptyAtlas() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] split = [.. Enumerable.Range(0, 256).Select(static i => i % 16 < 8 ? new Vector4(1f, 0f, 0f, 1f) : new Vector4(0f, 0f, 1f, 1f))];
        PixelPass data = PassEncoderTests.Data(split, extent).Opaque;

        PixelFrame palettized = await PassEncoder.Rendered(new PixelPass.Quantized(data, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(2)), Dither.Off, 1f)), extent).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1f, palettized.View.Span[4, 2].X, 1e-2f);
        Assert.Equal(1f, palettized.View.Span[4, 12].Z, 1e-2f);

        PixelFrame iterativePalette = await PassEncoder.Rendered(new PixelPass.Quantized(data, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(130)), Dither.Off, 1f)), extent).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(1f, iterativePalette.View.Span[4, 2].X, 1e-2f);
        Assert.Equal(1f, iterativePalette.View.Span[4, 12].Z, 1e-2f);

        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated("AB", "Helvetica", 16d).ThrowIfFail();
        PixelFrame atlas = await PassEncoder.Rendered(new PixelPass.Generated(glyphs.Extent, glyphs), glyphs.Extent).RunAsync(TestContext.Current.CancellationToken);
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(atlas.Block).ToArray();
        Vector4[] first = [.. pixels.Where((_, index) => index % glyphs.Extent.Width < glyphs.Side)];
        Vector4[] second = [.. pixels.Where((_, index) => index % glyphs.Extent.Width >= glyphs.Side)];
        Assert.Contains(first, static pixel => pixel.W > 0.1f);
        Assert.Contains(second, static pixel => pixel.W > 0.1f);
        Assert.NotEqual(first, second);
        Expect.FailedReason(new PassGraph(static _ => UInt128.One, None).Compiled(new PixelPass.Generated(extent, glyphs), [], static _ => None), MetalReason.Mismatch);
    }

    // --- [VIEWPORT_PRESENTER]

    [Fact]
    public void FlippingTheImageLeavesTheViewportClipFixed() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] topRedBottomBlue = [.. Enumerable.Range(0, 16).Select(static i => i < 8 ? new Vector4(1f, 0f, 0f, 1f) : new Vector4(0f, 0f, 1f, 1f))];
        using IMTLTexture source = PassEncoderTests.Texture(device, extent, topRedBottomBlue);
        using IMTLTexture color0 = RenderTarget(device, extent);
        using IMTLTexture color1 = RenderTarget(device, extent);
        using ViewportPresenter presenter = new(device);
        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        Assert.NotNull(queue);

        PresentTarget target = new(MTLPixelFormat.RGBA32Float, MTLPixelFormat.RGBA32Float, MTLPixelFormat.Invalid, MTLPixelFormat.Invalid, SampleCount: 1, Blend: true);
        using (IMTLCommandBuffer? buffer = queue.CommandBuffer()) {
            Assert.NotNull(buffer);
            using MTLRenderPassDescriptor pass = new();
            pass.ColorAttachments[0].Texture = color0;
            pass.ColorAttachments[0].LoadAction = MTLLoadAction.Clear;
            pass.ColorAttachments[0].StoreAction = MTLStoreAction.Store;
            pass.ColorAttachments[0].ClearColor = new MTLClearColor(0d, 1d, 0d, 1d);
            pass.ColorAttachments[1].Texture = color1;
            pass.ColorAttachments[1].LoadAction = MTLLoadAction.Clear;
            pass.ColorAttachments[1].StoreAction = MTLStoreAction.Store;
            using IMTLRenderCommandEncoder? encoder = buffer.CreateRenderCommandEncoder(pass);
            Assert.NotNull(encoder);
            _ = presenter.Draw(encoder, target, source, opacity: 0.5f, flipY: true, clip: Some(new UnitRect(UnitPoint.Start, UnitPoint.Bottom))).ThrowIfFail();
            encoder.EndEncoding();
            buffer.Commit();
            buffer.WaitUntilCompleted();
            Assert.Equal(MTLCommandBufferStatus.Completed, buffer.Status);
        }

        Vector4[] pixels = PassEncoderTests.Read(color0, extent);
        Assert.All(pixels, static (pixel, index) => Assert.Equal(
            index % 4 >= 2 ? new Vector4(0f, 1f, 0f, 1f)
                : index < 8 ? new Vector4(0f, 0.5f, 0.5f, 1f) : new Vector4(0.5f, 0.5f, 0f, 1f),
            pixel));
    }

    // --- [FIXTURES]

    private static IMTLTexture RenderTarget(IMTLDevice device, PixelExtent extent) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.RenderTarget | MTLTextureUsage.ShaderRead;
        IMTLTexture? texture = device.CreateTexture(descriptor);
        Assert.NotNull(texture);
        return texture;
    }
}
