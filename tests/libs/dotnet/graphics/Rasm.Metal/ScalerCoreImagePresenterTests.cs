using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Files;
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
        PixelExtent low = PixelExtent.Validated(64, 64).ThrowIfFail();
        PixelExtent high = PixelExtent.Validated(128, 128).ThrowIfFail();
        Vector4[] color = [.. Enumerable.Repeat(new Vector4(0.5f, 0.25f, 0.75f, 1f), 64 * 64)];
        Vector4[] zeros = [.. Enumerable.Repeat(new Vector4(0f, 0f, 0f, 1f), 64 * 64)];
        Vector4[] depth = [.. Enumerable.Repeat(new Vector4(0.5f, 0.5f, 0.5f, 1f), 64 * 64)];
        Vector4[] normal = [.. Enumerable.Repeat(new Vector4(0f, 0f, 1f, 1f), 64 * 64)];
        PixelPass colorPass = MetalTests.Data(color, low).Opaque;

        for (int round = 0; round < 3; round++) {
            PixelFrame spatial = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Spatial(UpscaleColorMode.Linear)), high).Run();
            Assert.AreEqual(high, spatial.Extent);
            Assert.AreEqual(0.5f, spatial.View.Span[64, 64].X, 5e-2f);
        }

        TemporalHistory history = new();
        PixelPass exposure = MetalTests.Data([Vector4.One], PixelExtent.Validated(1, 1).ThrowIfFail()).Opaque;
        TemporalInputs inputs = new(history, MetalTests.Data(depth, low).Opaque, MetalTests.Data(zeros, low).Opaque, Vector2.Zero, Vector2.One, DepthReversed: false, Reset: true) {
            Exposure = Some(exposure),
        };
        PixelFrame temporal = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Temporal(inputs)), high).Run();
        Assert.AreEqual(high, temporal.Extent);
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(temporal.View.Span[64, 64])));

        TemporalDenoiseGuides guides = new(colorPass, MetalTests.Data(zeros, low).Opaque, MetalTests.Data(normal, low).Opaque, MetalTests.Data(depth, low).Opaque, Matrix4x4.Identity, Matrix4x4.Identity);
        PixelFrame temporalDenoised = PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.TemporalDenoised(inputs with { History = new TemporalHistory() }, guides)), high).Run();
        Assert.AreEqual(high, temporalDenoised.Extent);
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(temporalDenoised.View.Span[64, 64])));

        PixelExtent huge = PixelExtent.Validated(1024, 1024).ThrowIfFail();
        MetalTests.AssertFailedReason(PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, huge, new UpscaleMethod.Temporal(inputs)), huge).RunSafe(), ImagingReason.Range);

        PixelExtent mismatched = PixelExtent.Validated(32, 32).ThrowIfFail();
        TemporalInputs badGuide = inputs with { Depth = MetalTests.Data([.. Enumerable.Repeat(Vector4.One, 32 * 32)], mismatched).Opaque };
        MetalTests.AssertFailedReason(PassEncoder.Rendered(new PixelPass.Upscaled(colorPass, high, new UpscaleMethod.Temporal(badGuide)), high).RunSafe(), MetalReason.Mismatch);
    }

    // --- [CORE_IMAGE_AND_IMAGE_DECODING]

    [TestMethod]
    public async Task CoreImagePaletteGlyphsAndImageDecodingWorkEndToEnd() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] split = [.. Enumerable.Range(0, 256).Select(static i => i % 16 < 8 ? new Vector4(1f, 0f, 0f, 1f) : new Vector4(0f, 0f, 1f, 1f))];
        PixelPass data = MetalTests.Data(split, extent).Opaque;

        PixelFrame palettized = await PassEncoder.Rendered(new PixelPass.Quantized(data, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(2)), Dither.Off, 1f)), extent).RunAsync(CancellationToken.None);
        Assert.AreEqual(1f, palettized.View.Span[4, 2].X, 1e-2f);
        Assert.AreEqual(1f, palettized.View.Span[4, 12].Z, 1e-2f);

        PixelFrame iterativePalette = await PassEncoder.Rendered(new PixelPass.Quantized(data, new QuantizationScheme.Palette(new PaletteSource.Reduced(Some(130)), Dither.Off, 1f)), extent).RunAsync(CancellationToken.None);
        Assert.IsTrue(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(iterativePalette.View.Span[4, 2])));

        ProceduralField.Glyphs glyphs = ProceduralField.Glyphs.Validated("AB", "Helvetica", 16d).ThrowIfFail();
        PixelExtent atlasExtent = PixelExtent.Validated(glyphs.Columns * glyphs.Side, (glyphs.Elements.Count + glyphs.Columns - 1) / glyphs.Columns * glyphs.Side).ThrowIfFail();
        PixelFrame atlas = await PassEncoder.Rendered(new PixelPass.Generated(atlasExtent, glyphs), atlasExtent).RunAsync(CancellationToken.None);
        Assert.Contains(static p => p.X > 0.1f, MemoryMarshal.Cast<float, Vector4>(atlas.Block).ToArray());

        DirectoryInfo temp = Directory.CreateTempSubdirectory();
        try {
            string path = Path.Combine(temp.FullName, "sample.png");
            await using (FileStream stream = File.Create(path))
                await new ImageFile.Raster(new PixelFrame(default, extent, extent, block => split.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))), None, Alpha: false, new RasterCodec.Png(Wide: false))
                    .Write(new FileMetadata("Rasm.Metal.Tests", DateTimeOffset.UnixEpoch, 72d, Empty), stream).RunAsync(CancellationToken.None);
            PixelFrame decoded = await ImageDecoding.Read(path).RunAsync(CancellationToken.None);
            Assert.AreEqual(extent, decoded.Extent);
            Assert.AreEqual(1f, decoded.View.Span[0, 0].X, 2e-2f);
        } finally {
            temp.Delete(recursive: true);
        }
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

        foreach (DenoiseQuality quality in new[] { DenoiseQuality.Fast, DenoiseQuality.Balanced }) {
            Vector3[] expected = StockOidn.Render(queue, extent, color, [], [], new StockOidnOptions("RT", "color", Hdr: true, CleanAux: false, Directional: false, quality));
            PixelFrame actual = PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Beauty(None), quality), extent).Run();
            AssertOidnClose(expected, actual, 0.02f);
        }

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

    private static void AssertOidnClose(Vector3[] expected, PixelFrame actual, float tolerance) {
        ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(actual.Block);
        Assert.HasCount(expected.Length, pixels);
        for (int i = 0; i < expected.Length; i++) {
            Vector3 diff = Vector3.Abs(pixels[i].AsVector3() - expected[i]) / Vector3.Max(Vector3.One, Vector3.Abs(expected[i]));
            float maxErr = float.Max(diff.X, float.Max(diff.Y, diff.Z));
            Assert.IsLessThanOrEqualTo(tolerance, maxErr, string.Create(CultureInfo.InvariantCulture, $"OIDN pixel {i} mismatch: err={maxErr}"));
        }
    }
}
