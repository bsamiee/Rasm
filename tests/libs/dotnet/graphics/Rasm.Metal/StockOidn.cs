using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] -----------------------------------------------------------------------

internal static unsafe class StockOidn {

    // --- [DEVICE]

    static StockOidn() =>
        NativeLibrary.SetDllImportResolver(typeof(StockOidnApi).Assembly, static (name, _, _) =>
            NativeLibrary.Load(Path.Join(NSBundle.MainBundle.ResourcePath, "stock-oidn", "lib", name)));

    internal static Vector3[] Render(IMTLCommandQueue queue, PixelExtent extent, Vector4[] color, Vector4[] albedo, Vector4[] normal, bool cleanAux) {
        void* handle = (void*)(nint)queue.Handle;
        OIDNDeviceImpl* device = StockOidnApi.oidnNewMetalDevice(&handle, 1);
        try {
            Check(device);
            Assert.IsTrue(device is not null, "Stock OIDN could not create a Metal device");
            StockOidnApi.oidnCommitDevice(device);
            Check(device);
            fixed (byte* rt = "RT\0"u8) {
                OIDNFilterImpl* filter = StockOidnApi.oidnNewFilter(device, (sbyte*)rt);
                try {
                    Check(device);
                    Assert.IsTrue(filter is not null, "Stock OIDN could not create an RT filter");
                    return Render(device, filter, extent, color, albedo, normal, cleanAux);
                } finally {
                    StockOidnApi.oidnReleaseFilter(filter);
                }
            }
        } finally {
            StockOidnApi.oidnReleaseDevice(device);
        }
    }

    // --- [FILTER]

    private static Vector3[] Render(OIDNDeviceImpl* device, OIDNFilterImpl* filter, PixelExtent extent, Vector4[] color, Vector4[] albedo, Vector4[] normal, bool cleanAux) {
        Input(device, filter, extent, "color\0"u8, color);
        if (albedo.Length > 0)
            Input(device, filter, extent, "albedo\0"u8, albedo);
        if (normal.Length > 0)
            Input(device, filter, extent, "normal\0"u8, normal);

        Vector3[] pixels = new Vector3[color.Length];
        nuint bytes = (nuint)(pixels.Length * sizeof(Vector3));
        OIDNBufferImpl* output = StockOidnApi.oidnNewBuffer(device, bytes);
        try {
            Check(device);
            Assert.IsTrue(output is not null, "Stock OIDN could not allocate an output buffer");
            Bound(filter, extent, "output\0"u8, output);
            fixed (byte* hdr = "hdr\0"u8, clean = "cleanAux\0"u8, quality = "quality\0"u8) {
                StockOidnApi.oidnSetFilterBool(filter, (sbyte*)hdr, value: true);
                StockOidnApi.oidnSetFilterBool(filter, (sbyte*)clean, cleanAux);
                StockOidnApi.oidnSetFilterInt(filter, (sbyte*)quality, (int)OIDNQuality.OIDN_QUALITY_HIGH);
            }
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
