using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Xunit;

namespace Rasm.Metal.Denoising.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class StockOidn {
    static StockOidn()
        => NativeLibrary.SetDllImportResolver(typeof(StockOidnApi).Assembly, static (name, _, _) =>
            NativeLibrary.Load(Path.Join(NSBundle.MainBundle.ResourcePath, "stock-oidn", "lib", name)));

    internal static Vector3[] Render(IMTLCommandQueue queue, PixelExtent extent,
        Vector4[] primary, Vector4[] albedo, Vector4[] normal, DenoiseFilter<Picture> mode, DenoiseQuality quality) {
        void* handle = (void*)(nint)queue.Handle;
        OIDNDeviceImpl* device = StockOidnApi.oidnNewMetalDevice(&handle, 1);
        try {
            Check(device);
            Assert.True(device is not null, "Stock OIDN could not create a Metal device");
            StockOidnApi.oidnCommitDevice(device);
            Check(device);
            ReadOnlySpan<byte> filterType = mode is DenoiseFilter<Picture>.Lightmap ? "RTLightmap\0"u8 : "RT\0"u8;
            fixed (byte* filterName = filterType) {
                OIDNFilterImpl* filter = StockOidnApi.oidnNewFilter(device, (sbyte*)filterName);
                try {
                    Check(device);
                    Assert.True(filter is not null, $"Stock OIDN could not create {mode} filter");
                    return Render(device, filter, extent, primary, albedo, normal, mode, quality);
                } finally {
                    StockOidnApi.oidnReleaseFilter(filter);
                }
            }
        } finally {
            StockOidnApi.oidnReleaseDevice(device);
        }
    }

    private static Vector3[] Render(OIDNDeviceImpl* device, OIDNFilterImpl* filter, PixelExtent extent,
        Vector4[] primary, Vector4[] albedo, Vector4[] normal, DenoiseFilter<Picture> mode, DenoiseQuality quality) {
        ReadOnlySpan<byte> primaryName = mode switch {
            DenoiseFilter<Picture>.Beauty or DenoiseFilter<Picture>.Lightmap => "color\0"u8,
            DenoiseFilter<Picture>.Albedo => "albedo\0"u8,
            DenoiseFilter<Picture>.Normal => "normal\0"u8,
        };
        Input(device, filter, extent, primaryName, primary);
        Seq((Name: "albedo\0"u8.ToArray(), Pixels: albedo), (Name: "normal\0"u8.ToArray(), Pixels: normal))
            .Filter(static plane => plane.Pixels.Length > 0)
            .Iter(plane => Input(device, filter, extent, plane.Name, plane.Pixels));

        Vector3[] pixels = new Vector3[primary.Length];
        nuint bytes = (nuint)(pixels.Length * sizeof(Vector3));
        OIDNBufferImpl* output = StockOidnApi.oidnNewBuffer(device, bytes);
        try {
            Check(device);
            Assert.True(output is not null, "Stock OIDN could not allocate an output buffer");
            Bound(filter, extent, "output\0"u8, output);
            ApplyParameters(filter, mode, quality);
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

    private static void ApplyParameters(OIDNFilterImpl* filter, DenoiseFilter<Picture> mode, DenoiseQuality quality) {
        (byte[] Name, bool State)[] flags = mode switch {
            DenoiseFilter<Picture>.Beauty beauty => [("hdr\0"u8.ToArray(), true), ("cleanAux\0"u8.ToArray(), beauty.Guides.Exists(static guide => guide.Prefilter is GuidePrefilter.None))],
            DenoiseFilter<Picture>.Lightmap lightmap => [("directional\0"u8.ToArray(), lightmap.Directional)],
            DenoiseFilter<Picture>.Albedo or DenoiseFilter<Picture>.Normal => [],
        };
        toSeq(flags).Iter(flag => {
            fixed (byte* text = flag.Name)
                StockOidnApi.oidnSetFilterBool(filter, (sbyte*)text, flag.State);
        });
        OIDNQuality native = quality switch {
            DenoiseQuality.Fast => OIDNQuality.OIDN_QUALITY_FAST,
            DenoiseQuality.Balanced => OIDNQuality.OIDN_QUALITY_BALANCED,
            DenoiseQuality.High => OIDNQuality.OIDN_QUALITY_HIGH,
        };
        fixed (byte* qualityName = "quality\0"u8)
            StockOidnApi.oidnSetFilterInt(filter, (sbyte*)qualityName, (int)native);
    }

    private static void Input(OIDNDeviceImpl* device, OIDNFilterImpl* filter, PixelExtent extent, ReadOnlySpan<byte> name, Vector4[] pixels) {
        Vector3[] rgb = [.. pixels.Select(Vector.AsVector3)];
        nuint bytes = (nuint)(rgb.Length * sizeof(Vector3));
        OIDNBufferImpl* buffer = StockOidnApi.oidnNewBuffer(device, bytes);
        try {
            Check(device);
            Assert.True(buffer is not null, "Stock OIDN could not allocate an input buffer");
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
        Assert.True(status is OIDNError.OIDN_ERROR_NONE, $"Stock OIDN: {Marshal.PtrToStringUTF8((nint)message)}");
    }
}
