using System.Globalization;
using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextureSamples {
    private static readonly PixelContent.Colors s_associated = new(AlphaConvention.Associated);

    public static PixelFrame Frame(ReadOnlyMemory<Vector4> pixels, PixelExtent extent, PixelContent? content = null)
        => new(default, extent, extent, content ?? s_associated, PixelSamples.Fill(pixels));

    public static Picture Pass(Vector4[] pixels, PixelExtent? extent = null)
        => Picture.Of(extent is null ? PixelFrame.Row(pixels, s_associated).ThrowIfFail() : Frame(pixels, extent));

    extension(PixelExtent extent) {
        public Picture Sampled(Func<(int X, int Y, int Index), Vector4> sample)
            => Picture.Of(new PixelFrame(default, extent, extent, s_associated, index => sample((index % extent.Width, index / extent.Width, index))));

        public Picture Solid(Vector4 color)
            => Picture.Of(new PixelFrame(default, extent, extent, s_associated, PixelSamples.Fill(extent.Width, extent.Height, color)));
    }

    public static IMTLTexture Allocate(IMTLDevice device, PixelExtent extent, MTLPixelFormat format, MTLTextureUsage usage, MTLStorageMode storage = MTLStorageMode.Shared) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(format, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = storage;
        descriptor.Usage = usage;
        return device.CreateTexture(descriptor)
            ?? throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Metal refused a {extent.Width} × {extent.Height} {format} texture for {usage} in {storage} storage."));
    }

    public static IMTLTexture Texture(IMTLDevice device, PixelExtent extent, ReadOnlySpan<Vector4> pixels) {
        ArgumentOutOfRangeException.ThrowIfNotEqual(pixels.Length, extent.Width * extent.Height, nameof(pixels));
        IMTLTexture texture = Allocate(device, extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);
        try {
            unsafe {
                fixed (Vector4* start = pixels)
                    texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)start, (nuint)extent.Width * (nuint)sizeof(Vector4));
            }

            return texture;
        } catch {
            texture.Dispose();
            throw;
        }
    }

    public static Vector4[] Read(IMTLTexture texture) => Read<Vector4>(texture, MTLPixelFormat.RGBA32Float, 1);
    public static Half[] ReadRgba16(IMTLTexture texture) => Read<Half>(texture, MTLPixelFormat.RGBA16Float, PixelSamples.Channels);
    public static byte[] ReadBgra8(IMTLTexture texture) => Read<byte>(texture, MTLPixelFormat.BGRA8Unorm, PixelSamples.Channels);

    private static T[] Read<T>(IMTLTexture texture, MTLPixelFormat format, int elementsPerTexel) where T : unmanaged {
        (MTLTextureType type, MTLPixelFormat actual, MTLStorageMode storage, bool framebufferOnly) =
            (texture.TextureType, texture.PixelFormat, texture.StorageMode, texture.FramebufferOnly);
        if ((type, actual, storage, framebufferOnly) != (MTLTextureType.k2D, format, MTLStorageMode.Shared, false))
            throw new InvalidOperationException($"Expected a shared 2D {format} texture, received {type} {actual} in {storage} storage (framebuffer-only {framebufferOnly}).");

        (nuint width, nuint height) = (texture.Width, texture.Height);
        nuint rowElements = checked(width * (nuint)elementsPerTexel);
        T[] pixels = GC.AllocateUninitializedArray<T>(checked((int)(rowElements * height)));
        unsafe {
            fixed (T* start = pixels)
                texture.GetBytes((nint)start, rowElements * (nuint)sizeof(T), MTLRegion.Create2D(0, 0, width, height), 0);
        }

        return pixels;
    }
}
