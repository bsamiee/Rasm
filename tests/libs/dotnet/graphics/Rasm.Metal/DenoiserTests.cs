using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class DenoiserTests {

    // --- [GUIDED]

    [TestMethod]
    public void GuidedHdrDenoiseMatchesStockOidnOnTheSameDevice() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        using PassEncoder encoder = PassEncoder.For(device).Run();
        PixelExtent extent = PixelExtent.Validated(61, 37).ThrowIfFail();
        Vector4[] color = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(index => NoisyColor(index, extent.Width))];
        Vector4[] albedo = [.. color.Select((_, index) => Left(index, extent.Width) ? new Vector4(0.25f, 0.625f, 0.875f, 1f) : new Vector4(0.875f, 0.25f, 0.375f, 1f))];
        Vector4[] normal = [.. color.Select((_, index) => Left(index, extent.Width) ? new Vector4(0f, 0f, 1f, 1f) : new Vector4(0.6f, 0f, 0.8f, 1f))];
        DenoiseGuides guides = new(PassEncoderTests.Data(albedo, extent), Some(PassEncoderTests.Data(normal, extent)), Clean: true);
        PixelPass filtered = new PixelPass.Denoised(PassEncoderTests.Data(color, extent), new DenoiseFilter.Beauty(Some(guides)), DenoiseQuality.High);

        using IMTLCommandQueue? referenceQueue = device.CreateCommandQueue();
        Assert.IsNotNull(referenceQueue);
        const float Tolerance = 0.01f;
        Vector3[] expected = StockOidn.Render(referenceQueue, extent, color, albedo, normal, cleanAux: true);
        Vector3[] changedAlbedo = StockOidn.Render(referenceQueue, extent, color, [.. albedo.Reverse()], normal, cleanAux: true);
        Vector3[] withoutNormal = StockOidn.Render(referenceQueue, extent, color, albedo, [], cleanAux: true);
        Vector3[] uncleanGuides = StockOidn.Render(referenceQueue, extent, color, albedo, normal, cleanAux: false);
        Assert.Contains(static pixel => pixel.X > 1f, expected, "Stock OIDN must retain HDR values");
        Assert.IsGreaterThan(Tolerance, Difference(expected, changedAlbedo), "Changing albedo must affect the stock result");
        Assert.IsGreaterThan(Tolerance, Difference(expected, withoutNormal), "Omitting normals must affect the stock result");
        Assert.IsGreaterThan(Tolerance, Difference(expected, uncleanGuides), "Changing cleanAux must affect the stock result");
        Assert.IsGreaterThan(Tolerance, Difference(expected, color.Select(Vector.AsVector3)), "Denoising must affect the stock result");

        PixelFrame rendered = PassEncoder.Rendered(filtered, extent).Run();
        Assert.AreEqual(extent, rendered.Extent);
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        Assert.HasCount(expected.Length, pixels);
        Assert.AreSequenceEqual(expected, pixels.Select(static pixel => pixel.AsVector3()), EqualityComparer<Vector3>.Create(static (reference, actual) => RelativeError(reference, actual) <= Tolerance), "Relative RGB error");
        Assert.AreSequenceEqual(color.Select(static pixel => pixel.W), pixels.Select(static pixel => pixel.W));
    }

    private static float Difference(Vector3[] expected, IEnumerable<Vector3> actual) => expected.Zip(actual, RelativeError).Max();

    private static float RelativeError(Vector3 expected, Vector3 actual) {
        Vector3 channels = Vector3.Abs(actual - expected) / Vector3.Max(Vector3.One, Vector3.Abs(expected));
        return float.Max(channels.X, float.Max(channels.Y, channels.Z));
    }

    private static bool Left(int index, int width) => index % width < width / 2;

    private static Vector4 NoisyColor(int index, int width) {
        int phase = index % width * 13 + index / width * 7;
        float noise = (phase % 17 - 8) * 0.125f;
        Vector3 light = Left(index, width) ? new Vector3(1.375f, 2.75f, 4.125f) : new Vector3(7.5f, 2.25f, 1.5f);
        return new Vector4(light + new Vector3(noise, -0.5f * noise, 0.75f * noise), 0.125f + index % 8 * 0.0625f);
    }

    // --- [MODES]

    [TestMethod]
    public void AllOidnModesAndQualitiesMatchParameterizedStockOidnAndRejectMismatchedGuides() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        Vector4[] color = [.. Enumerable.Range(0, 48 * 32).Select(static i => new Vector4(0.5f + (i * 7 % 13 - 6) * 0.05f, 0.4f, 0.3f, 1f))];
        Vector4[] normal = [.. Enumerable.Repeat(new Vector4(0f, 0f, 1f, 1f), 48 * 32)];
        PixelPass data = PassEncoderTests.Data(color, extent).Opaque;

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
        PixelFrame dirActual = PassEncoder.Rendered(new PixelPass.Denoised(PassEncoderTests.Data(normal, extent).Opaque, new DenoiseFilter.Lightmap(Directional: true), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(dirExpected, dirActual, 0.02f);

        Vector3[] albedoExpected = StockOidn.Render(queue, extent, color, [], [], new StockOidnOptions("RT", "albedo", Hdr: false, CleanAux: false, Directional: false, DenoiseQuality.Fast));
        PixelFrame albedoActual = PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Albedo(), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(albedoExpected, albedoActual, 0.02f);

        Vector3[] normalExpected = StockOidn.Render(queue, extent, normal, [], [], new StockOidnOptions("RT", "normal", Hdr: false, CleanAux: false, Directional: false, DenoiseQuality.Fast));
        PixelFrame normalActual = PassEncoder.Rendered(new PixelPass.Denoised(PassEncoderTests.Data(normal, extent).Opaque, new DenoiseFilter.Normal(), DenoiseQuality.Fast), extent).Run();
        AssertOidnClose(normalExpected, normalActual, 0.02f);

        PixelExtent smaller = PixelExtent.Validated(16, 16).ThrowIfFail();
        DenoiseGuides badGuides = new(PassEncoderTests.Data([.. Enumerable.Repeat(Vector4.One, 256)], smaller).Opaque, None, Clean: true);
        PassEncoderTests.AssertFailedReason(PassEncoder.Rendered(new PixelPass.Denoised(data, new DenoiseFilter.Beauty(Some(badGuides)), DenoiseQuality.Fast), extent).RunSafe(), MetalReason.Mismatch);
    }

    private static void AssertOidnClose(Vector3[] expected, PixelFrame actual, float tolerance)
        => Assert.AreSequenceEqual(
            expected,
            MemoryMarshal.Cast<float, Vector4>(actual.Block).ToArray().Select(static pixel => pixel.AsVector3()),
            EqualityComparer<Vector3>.Create((reference, pixel) => Vector3.LessThanOrEqualAll(Vector3.Abs(pixel - reference) / Vector3.Max(Vector3.One, Vector3.Abs(reference)), new Vector3(tolerance))),
            "OIDN pixel mismatch");
}
