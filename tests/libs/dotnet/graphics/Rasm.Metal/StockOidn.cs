using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Tests;

// --- [MODELS] ---------------------------------------------------------------------------

internal sealed record StockOidnOptions(
    string FilterType = "RT",
    string PrimaryInput = "color",
    bool Hdr = true,
    bool CleanAux = false,
    bool Directional = false,
    DenoiseQuality? Quality = null);

// --- [OPERATIONS] -----------------------------------------------------------------------

internal static unsafe class StockOidn {

    // --- [DEVICE]

    static StockOidn() =>
        NativeLibrary.SetDllImportResolver(typeof(StockOidnApi).Assembly, static (name, _, _) =>
            NativeLibrary.Load(Path.Join(NSBundle.MainBundle.ResourcePath, "stock-oidn", "lib", name)));

    internal static Vector3[] Render(IMTLCommandQueue queue, PixelExtent extent, Vector4[] color, Vector4[] albedo, Vector4[] normal, bool cleanAux) =>
        Render(queue, extent, color, albedo, normal, new StockOidnOptions(CleanAux: cleanAux, Quality: DenoiseQuality.High));

    internal static Vector3[] Render(IMTLCommandQueue queue, PixelExtent extent, Vector4[] primary, Vector4[] albedo, Vector4[] normal, StockOidnOptions options) {
        void* handle = (void*)(nint)queue.Handle;
        OIDNDeviceImpl* device = StockOidnApi.oidnNewMetalDevice(&handle, 1);
        try {
            Check(device);
            Assert.IsTrue(device is not null, "Stock OIDN could not create a Metal device");
            StockOidnApi.oidnCommitDevice(device);
            Check(device);
            byte[] filterBytes = [.. System.Text.Encoding.UTF8.GetBytes(options.FilterType), 0];
            fixed (byte* filterName = filterBytes) {
                OIDNFilterImpl* filter = StockOidnApi.oidnNewFilter(device, (sbyte*)filterName);
                try {
                    Check(device);
                    Assert.IsTrue(filter is not null, $"Stock OIDN could not create {options.FilterType} filter");
                    return Render(device, filter, extent, primary, albedo, normal, options);
                } finally {
                    StockOidnApi.oidnReleaseFilter(filter);
                }
            }
        } finally {
            StockOidnApi.oidnReleaseDevice(device);
        }
    }

    // --- [FILTER]

    private static Vector3[] Render(OIDNDeviceImpl* device, OIDNFilterImpl* filter, PixelExtent extent, Vector4[] primary, Vector4[] albedo, Vector4[] normal, StockOidnOptions options) {
        byte[] primaryName = [.. System.Text.Encoding.UTF8.GetBytes(options.PrimaryInput), 0];
        Input(device, filter, extent, primaryName, primary);
        if (albedo.Length > 0)
            Input(device, filter, extent, "albedo\0"u8, albedo);
        if (normal.Length > 0)
            Input(device, filter, extent, "normal\0"u8, normal);

        Vector3[] pixels = new Vector3[primary.Length];
        nuint bytes = (nuint)(pixels.Length * sizeof(Vector3));
        OIDNBufferImpl* output = StockOidnApi.oidnNewBuffer(device, bytes);
        try {
            Check(device);
            Assert.IsTrue(output is not null, "Stock OIDN could not allocate an output buffer");
            Bound(filter, extent, "output\0"u8, output);
            ApplyParameters(filter, options);
            StockOidnApi.oidnCommitFilter(filter);
            Check(device);
            StockOidnApi.oidnExecuteFilter(filter);
            Check(device);
            fixed (Vector3* start = pixels)
                StockOidnApi.oidnReadBuffer(output, 0, bytes, start);
            Check(device);
            return pixels;
        } finally {
            StockOidnApi.oidnReleaseBuffer(output);
        }
    }

    private static void ApplyParameters(OIDNFilterImpl* filter, StockOidnOptions options) {
        if (options.FilterType is "RT" && options.PrimaryInput is "color") {
            fixed (byte* hdr = "hdr\0"u8, clean = "cleanAux\0"u8) {
                StockOidnApi.oidnSetFilterBool(filter, (sbyte*)hdr, options.Hdr);
                StockOidnApi.oidnSetFilterBool(filter, (sbyte*)clean, options.CleanAux);
            }
        } else if (options.FilterType is "RTLightmap") {
            fixed (byte* dir = "directional\0"u8)
                StockOidnApi.oidnSetFilterBool(filter, (sbyte*)dir, options.Directional);
        }
        OIDNQuality quality = options.Quality switch {
            DenoiseQuality.Fast => OIDNQuality.OIDN_QUALITY_FAST,
            DenoiseQuality.Balanced => OIDNQuality.OIDN_QUALITY_BALANCED,
            _ => OIDNQuality.OIDN_QUALITY_HIGH,
        };
        fixed (byte* qualityName = "quality\0"u8)
            StockOidnApi.oidnSetFilterInt(filter, (sbyte*)qualityName, (int)quality);
    }

    private static void Input(OIDNDeviceImpl* device, OIDNFilterImpl* filter, PixelExtent extent, ReadOnlySpan<byte> name, Vector4[] pixels) {
        Vector3[] rgb = [.. pixels.Select(Vector.AsVector3)];
        nuint bytes = (nuint)(rgb.Length * sizeof(Vector3));
        OIDNBufferImpl* buffer = StockOidnApi.oidnNewBuffer(device, bytes);
        try {
            Check(device);
            Assert.IsTrue(buffer is not null, "Stock OIDN could not allocate an input buffer");
            fixed (Vector3* first = rgb)
                StockOidnApi.oidnWriteBuffer(buffer, 0, bytes, first);
            Check(device);
            Bound(filter, extent, name, buffer);
            Check(device);
        } finally {
            StockOidnApi.oidnReleaseBuffer(buffer);
        }
    }

    private static void Bound(OIDNFilterImpl* filter, PixelExtent extent, ReadOnlySpan<byte> name, OIDNBufferImpl* buffer) {
        fixed (byte* text = name)
            StockOidnApi.oidnSetFilterImage(filter, (sbyte*)text, buffer, OIDNFormat.OIDN_FORMAT_FLOAT3, (nuint)extent.Width, (nuint)extent.Height, 0, 0, 0);
    }

    private static void Check(OIDNDeviceImpl* device) {
        sbyte* message = null;
        OIDNError status = StockOidnApi.oidnGetDeviceError(device, &message);
        Assert.AreEqual(OIDNError.OIDN_ERROR_NONE, status, $"Stock OIDN: {Marshal.PtrToStringUTF8((nint)message)}");
    }
}
