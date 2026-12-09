using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] -----------------------------------------------------------------------

public sealed partial class MetalTests {

    [TestMethod]
    public void GuidedHdrDenoiseMatchesStockOidnOnTheSameDevice() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        using PassEncoder encoder = PassEncoder.For(device).Run();
        PixelExtent extent = PixelExtent.Validated(61, 37).ThrowIfFail();
        Vector4[] color = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(index => NoisyColor(index, extent.Width))];
        Vector4[] albedo = [.. color.Select((_, index) => Left(index, extent.Width) ? new Vector4(0.25f, 0.625f, 0.875f, 1f) : new Vector4(0.875f, 0.25f, 0.375f, 1f))];
        Vector4[] normal = [.. color.Select((_, index) => Left(index, extent.Width) ? new Vector4(0f, 0f, 1f, 1f) : new Vector4(0.6f, 0f, 0.8f, 1f))];
        DenoiseGuides guides = new(Data(albedo, extent), Some<PixelPass>(Data(normal, extent)), Clean: true);
        PixelPass filtered = new PixelPass.Denoised(Data(color, extent), new DenoiseFilter.Beauty(Some(guides)), DenoiseQuality.High);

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
        ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block);
        Assert.HasCount(expected.Length, pixels);
        for (int index = 0; index < pixels.Length; index++) {
            float error = RelativeError(expected[index], pixels[index].AsVector3());
            Assert.IsLessThanOrEqualTo(Tolerance, error, string.Create(CultureInfo.InvariantCulture, $"Pixel {index} relative RGB error"));
            Assert.AreEqual(color[index].W, pixels[index].W);
        }
    }

    private static float Difference(Vector3[] expected, IEnumerable<Vector3> actual) =>
        expected.Zip(actual, RelativeError).Max();

    private static float RelativeError(Vector3 expected, Vector3 actual) {
        Vector3 channels = Vector3.Abs(actual - expected) / Vector3.Max(Vector3.One, Vector3.Abs(expected));
        return float.Max(channels.X, float.Max(channels.Y, channels.Z));
    }

    private static bool Left(int index, int width) => index % width < width / 2;

    private static Vector4 NoisyColor(int index, int width) {
        int phase = (index % width * 13) + (index / width * 7);
        float noise = ((phase % 17) - 8) * 0.125f;
        Vector3 light = Left(index, width) ? new Vector3(1.375f, 2.75f, 4.125f) : new Vector3(7.5f, 2.25f, 1.5f);
        return new Vector4(light + new Vector3(noise, -0.5f * noise, 0.75f * noise), 0.125f + (index % 8 * 0.0625f));
    }
}
