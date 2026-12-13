using System.Collections.Generic;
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

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class ScalerCoreImagePresenterTests {

    // --- [METALFX_SCALERS]

    [TestMethod]
    public void MetalFxSpatialTemporalAndTemporalDenoisedScaleCleanlyAndValidateBounds() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent low = PixelExtent.Validated(64, 64).ThrowIfFail();
        PixelExtent high = PixelExtent.Validated(128, 128).ThrowIfFail();
        int pixels = low.Width * low.Height;
        Vector4[] color = [.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), pixels)];
        Vector4[] zeros = [.. Enumerable.Repeat(new Vector4(0f, 0f, 0f, 1f), pixels)];
        Vector4[] depth = [.. Enumerable.Repeat(new Vector4(0.5f, 0.5f, 0.5f, 1f), pixels)];
        Vector4[] normal = [.. Enumerable.Repeat(new Vector4(0f, 0f, 1f, 1f), pixels)];
        PixelPass colorPass = MetalTests.Data(color, low).Opaque;

        UpscaleMethod.Spatial spatialMode = new(UpscaleColorMode.Linear);
        PixelPass spatialPass = new PixelPass.Upscaled(colorPass, high, spatialMode);
        IO<PixelFrame> spatialResult = PassEncoder.Rendered(spatialPass, high);
        Scaled(MTLFXSpatialScalerDescriptor.SupportsDevice(device), spatialResult, spatial => {
            CheckSpatial(spatial);
            toSeq(Range(1, 2)).Iter(_ => CheckSpatial(spatialResult.Run()));

            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture source = MetalTests.Texture(device, low, color);
            using IMTLTexture shared = RenderTarget(device, high);
            PixelPass boundSpatialPass = new PixelPass.Upscaled(new PixelPass.Frame(), high, spatialMode);
            using MPSCommandBuffer command = encoder.Encode(boundSpatialPass, new FrameTextures(source, shared, FrozenDictionary<GuideRole, IMTLTexture>.Empty)).Run();
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
            Assert.IsTrue(MetalTests.Read(shared, high).All(pixel => Vector4.Distance(pixel, color[0]) <= 5e-2f));

            void CheckSpatial(PixelFrame frame) {
                Assert.AreEqual(high, frame.Extent);
                Assert.AreEqual(0.5f, frame.View.Span[high.Height / 2, high.Width / 2].X, 5e-2f);
            }
        });

        TemporalHistory history = new();
        PixelPass exposure = MetalTests.Data([Vector4.One], PixelExtent.Validated(1, 1).ThrowIfFail()).Opaque;
        TemporalInputs inputs = new(history, MetalTests.Data(depth, low).Opaque, MetalTests.Data(zeros, low).Opaque, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true) {
            Exposure = Some(exposure),
        };
        IO<PixelFrame> temporalResult = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Temporal(inputs)), high);
        Scaled(MTLFXTemporalScalerDescriptor.SupportsDevice(device), temporalResult, temporal => {
            CheckTemporal(temporal);

            int excessiveScale = (int)float.Floor(MTLFXTemporalScalerDescriptor.GetSupportedInputContentMaxScale(device)) + 1;
            PixelExtent huge = PixelExtent.Validated(low.Width * excessiveScale, low.Height * excessiveScale).ThrowIfFail();
            MetalTests.AssertFailedReason(PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, huge, new UpscaleMethod.Temporal(inputs)), huge).RunSafe(), ImagingReason.Range);
        });

        TemporalDenoiseGuides guides = new(colorPass, MetalTests.Data(zeros, low).Opaque, MetalTests.Data(normal, low).Opaque, MetalTests.Data(depth, low).Opaque, Matrix4x4.Identity, Matrix4x4.Identity);
        IO<PixelFrame> denoisedResult = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.TemporalDenoised(inputs with { History = new TemporalHistory() }, guides)), high);
        Scaled(MTLFXTemporalDenoisedScalerDescriptor.SupportsDevice(device), denoisedResult, CheckTemporal);

        PixelExtent mismatched = PixelExtent.Validated(32, 32).ThrowIfFail();
        TemporalInputs badGuide = inputs with { Depth = MetalTests.Data([.. Enumerable.Repeat(Vector4.One, 32 * 32)], mismatched).Opaque };
        MetalTests.AssertFailedReason(PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Temporal(badGuide)), high).RunSafe(), MetalReason.Mismatch);

        void CheckTemporal(PixelFrame frame) {
            Assert.AreEqual(high, frame.Extent);
            Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(frame.View.Span[high.Height / 2, high.Width / 2])));
        }

        static void Scaled(bool supported, IO<PixelFrame> render, Action<PixelFrame> verify) {
            Fin<PixelFrame> result = render.RunSafe();
            Assert.AreEqual(supported, result.IsSucc, result.ToString());
            result.Match(Succ: verify, Fail: _ => MetalTests.AssertFailedReason(result, MetalReason.Missing));
        }
    }

    // --- [CORE_IMAGE]

    [TestMethod]
    public async Task CoreImagePaletteAndGlyphsPreserveColorsAndRenderNonemptyAtlas() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] split = [.. Enumerable.Range(0, 256).Select(static i => i % 16 < 8 ? new Vector4(1f, 0f, 0f, 1f) : new Vector4(0f, 0f, 1f, 1f))];
        PixelPass data = MetalTests.Data(split, extent).Opaque;

        PixelFrame palettized = await PassEncoder.Rendered(new PixelPass.Quantized(data, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(2)), Dither.Off, 1f)), extent).RunAsync(CancellationToken.None);
        Assert.AreEqual(1f, palettized.View.Span[4, 2].X, 1e-2f);
        Assert.AreEqual(1f, palettized.View.Span[4, 12].Z, 1e-2f);

        PixelFrame iterativePalette = await PassEncoder.Rendered(new PixelPass.Quantized(data, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(130)), Dither.Off, 1f)), extent).RunAsync(CancellationToken.None);
        Assert.AreEqual(1f, iterativePalette.View.Span[4, 2].X, 1e-2f);
        Assert.AreEqual(1f, iterativePalette.View.Span[4, 12].Z, 1e-2f);

        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated("AB", "Helvetica", 16d).ThrowIfFail();
        PixelFrame atlas = await PassEncoder.Rendered(new PixelPass.Generated(glyphs.Extent, glyphs), glyphs.Extent).RunAsync(CancellationToken.None);
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(atlas.Block).ToArray();
        Vector4[] first = [.. pixels.Where((_, index) => index % glyphs.Extent.Width < glyphs.Side)];
        Vector4[] second = [.. pixels.Where((_, index) => index % glyphs.Extent.Width >= glyphs.Side)];
        Assert.Contains(static pixel => pixel.W > 0.1f, first);
        Assert.Contains(static pixel => pixel.W > 0.1f, second);
        Assert.IsFalse(first.SequenceEqual(second));
        MetalTests.AssertFailedReason(new PassGraph(static _ => UInt128.One).Compiled(new PixelPass.Generated(extent, glyphs), [], static _ => None), MetalReason.Mismatch);
    }

    // --- [VIEWPORT_PRESENTER]

    [TestMethod]
    public void ViewportPresenterDrawsWithFlipYOpacityPremulBlendAndMrtTargets() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] topRedBottomBlue = [.. Enumerable.Range(0, 16).Select(static i => i < 8 ? new Vector4(1f, 0f, 0f, 1f) : new Vector4(0f, 0f, 1f, 1f))];
        using IMTLTexture source = MetalTests.Texture(device, extent, topRedBottomBlue);
        using IMTLTexture color0 = RenderTarget(device, extent);
        using IMTLTexture color1 = RenderTarget(device, extent);
        using ViewportPresenter presenter = new(device);
        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        Assert.IsNotNull(queue);

        PresentTarget target = new(MTLPixelFormat.RGBA32Float, MTLPixelFormat.RGBA32Float, MTLPixelFormat.Invalid, MTLPixelFormat.Invalid, SampleCount: 1, Blend: true);
        using (IMTLCommandBuffer? buffer = queue.CommandBuffer()) {
            Assert.IsNotNull(buffer);
            using MTLRenderPassDescriptor pass = new();
            pass.ColorAttachments[0].Texture = color0;
            pass.ColorAttachments[0].LoadAction = MTLLoadAction.Clear;
            pass.ColorAttachments[0].StoreAction = MTLStoreAction.Store;
            pass.ColorAttachments[0].ClearColor = new MTLClearColor(0d, 1d, 0d, 1d);
            pass.ColorAttachments[1].Texture = color1;
            pass.ColorAttachments[1].LoadAction = MTLLoadAction.Clear;
            pass.ColorAttachments[1].StoreAction = MTLStoreAction.Store;
            using IMTLRenderCommandEncoder? encoder = buffer.CreateRenderCommandEncoder(pass);
            Assert.IsNotNull(encoder);
            _ = presenter.Draw(encoder, target, source, opacity: 0.5f, flipY: true).ThrowIfFail();
            encoder.EndEncoding();
            buffer.Commit();
            buffer.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, buffer.Status);
        }

        Vector4[] pixels = MetalTests.Read(color0, extent);
        Assert.AreEqual(0.5f, pixels[0].Z, 2e-2f);
        Assert.AreEqual(0.5f, pixels[0].Y, 2e-2f);
        Assert.AreEqual(0.5f, pixels[12].X, 2e-2f);
        Assert.AreEqual(0.5f, pixels[12].Y, 2e-2f);
    }

    // --- [OIDN_MODES]

    [TestMethod]
    public void AllOidnModesAndQualitiesMatchParameterizedStockOidnAndRejectMismatchedGuides() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        Vector4[] color = [.. Enumerable.Range(0, 48 * 32).Select(static i => new Vector4(0.5f + (((i * 7 % 13) - 6) * 0.05f), 0.4f, 0.3f, 1f))];
        Vector4[] normal = [.. Enumerable.Repeat(new Vector4(0f, 0f, 1f, 1f), 48 * 32)];
        PixelPass data = MetalTests.Data(color, extent).Opaque;

        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        Assert.IsNotNull(queue);

        Seq(DenoiseQuality.Fast, DenoiseQuality.Balanced).Iter(quality => {
            Vector3[] expected = StockOidn.Render(queue, extent, color, [], [], new StockOidnOptions("RT", "color", Hdr: true, CleanAux: false, Directional: false, quality));
            PixelFrame actual = PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Beauty(None), quality), extent).Run();
            AssertOidnClose(expected, actual, 0.02f);
        });

        Vector3[] lightmapExpected = StockOidn.Render(queue, extent, color, [], [], new StockOidnOptions("RTLightmap", "color", Hdr: true, CleanAux: false, Directional: false, DenoiseQuality.Fast));
        PixelFrame lightmapActual = PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Lightmap(Directional: false), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(lightmapExpected, lightmapActual, 0.02f);

        Vector3[] dirExpected = StockOidn.Render(queue, extent, normal, [], [], new StockOidnOptions("RTLightmap", "color", Hdr: false, CleanAux: false, Directional: true, DenoiseQuality.Fast));
        PixelFrame dirActual = PassEncoder.Rendered(new PixelPass.Denoised(MetalTests.Data(normal, extent).Opaque, new DenoiseFilter.Lightmap(Directional: true), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(dirExpected, dirActual, 0.02f);

        Vector3[] albedoExpected = StockOidn.Render(queue, extent, color, [], [], new StockOidnOptions("RT", "albedo", Hdr: false, CleanAux: false, Directional: false, DenoiseQuality.Fast));
        PixelFrame albedoActual = PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Albedo(), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(albedoExpected, albedoActual, 0.02f);

        Vector3[] normalExpected = StockOidn.Render(queue, extent, normal, [], [], new StockOidnOptions("RT", "normal", Hdr: false, CleanAux: false, Directional: false, DenoiseQuality.Fast));
        PixelFrame normalActual = PassEncoder.Rendered(new PixelPass.Denoised(MetalTests.Data(normal, extent).Opaque, new DenoiseFilter.Normal(), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(normalExpected, normalActual, 0.02f);

        PixelExtent smaller = PixelExtent.Validated(16, 16).ThrowIfFail();
        DenoiseGuides badGuides = new(MetalTests.Data([.. Enumerable.Repeat(Vector4.One, 256)], smaller).Opaque, None, Clean: true);
        MetalTests.AssertFailedReason(PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Beauty(Some(badGuides)), DenoiseQuality.Fast), extent).RunSafe(), MetalReason.Mismatch);
    }

    // --- [FIXTURES]

    private static IMTLTexture RenderTarget(IMTLDevice device, PixelExtent extent) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.RenderTarget | MTLTextureUsage.ShaderRead;
        IMTLTexture? texture = device.CreateTexture(descriptor);
        Assert.IsNotNull(texture);
        return texture;
    }

    private static void AssertOidnClose(Vector3[] expected, PixelFrame actual, float tolerance)
        => Assert.AreSequenceEqual(
            expected,
            MemoryMarshal.Cast<float, Vector4>(actual.Block).ToArray().Select(static pixel => pixel.AsVector3()),
            EqualityComparer<Vector3>.Create((reference, pixel) => Vector3.LessThanOrEqualAll(Vector3.Abs(pixel - reference) / Vector3.Max(Vector3.One, Vector3.Abs(reference)), new Vector3(tolerance))),
            "OIDN pixel mismatch");
}
