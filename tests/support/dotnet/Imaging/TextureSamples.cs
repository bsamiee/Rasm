using System.Numerics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Xunit;

namespace Rasm.Testing;

internal static class TextureSamples {
    public static PixelFrame Frame(Vector4[] pixels, PixelExtent extent) => new(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(pixels));

    public static PixelPass Pass(Vector4[] pixels, PixelExtent extent) => PixelPass.Of(Frame(pixels, extent));

    public static IMTLTexture Texture(IMTLDevice device, PixelExtent extent, Vector4[] pixels) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(
            MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite;
        return TexturePool.Written(Assert.IsType<IMTLTexture>(device.CreateTexture(descriptor), exactMatch: false), Frame(pixels, extent)).ThrowIfFail();
    }

    public static Vector4[] Read(IMTLTexture texture, PixelExtent extent) {
        Vector4[] pixels = new Vector4[extent.Width * extent.Height];
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, (nuint)(extent.Width * sizeof(Vector4)), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
        return pixels;
    }
}
