using Metal;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.AppKit.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MetalImagesTests {
    private sealed class Owner : IDisposable {
        internal int Disposed { get; private set; }

        public void Dispose() => Disposed++;
    }

    private static readonly SKSizeI s_size = new(29, 17);

    [Theory]
    [InlineData(MTLPixelFormat.RGB10A2Unorm, 4)]
    [InlineData(MTLPixelFormat.RGBA16Float, 8)]
    [InlineData(MTLPixelFormat.RGBA32Float, 16)]
    public void APrivateTextureOpensOnTheCpuWithItsExactTexelsFromOneCopy(MTLPixelFormat format, int texel) {
        IMTLDevice device = GraphiteDevice.Shared.ThrowIfFail().Device;
        byte[] texels = Texels(s_size.Width * texel);
        using IMTLTexture texture = Private(device, format, MTLTextureUsage.ShaderRead, texels);
        using Owner owner = new();
        using ImageSource source = MetalImages.Backed(texture, owner).ThrowIfFail();
        ImageSource.Backed backed = Assert.IsType<ImageSource.Backed>(source);

        using SKImage first = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
        using SKImage second = backed.Open(new PaintDevice.Raster()).ThrowIfFail();

        Assert.Equal(texels, Stored(first, texel));
        using SKPixmap one = Assert.IsType<SKPixmap>(first.PeekPixels(), exactMatch: false);
        using SKPixmap other = Assert.IsType<SKPixmap>(second.PeekPixels(), exactMatch: false);
        Assert.Equal(one.GetPixels(), other.GetPixels());
    }

    [Fact]
    public void AMappedTextureOpensInPlaceAndKeepsItsTexelsUntilItsLastImageReleases() {
        IMTLDevice device = GraphiteDevice.Shared.ThrowIfFail().Device;
        int row = 4 * s_size.Width;
        nuint alignment = device.GetMinimumLinearTextureAlignment(MTLPixelFormat.RGBA8Unorm);
        nuint stride = ((nuint)row + alignment - 1) / alignment * alignment;
        byte[] stored = Texels((int)stride);
        using IMTLBuffer? storage = device.CreateBuffer(stored, MTLResourceOptions.StorageModeShared);
        Assert.NotNull(storage);
        using MTLTextureDescriptor descriptor = Descriptor(MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead, MTLStorageMode.Shared);
        using IMTLTexture texture = Assert.IsType<IMTLTexture>(storage.CreateTexture(descriptor, 0, stride), exactMatch: false);
        using Owner owner = new();
        using ImageSource source = MetalImages.Backed(texture, owner).ThrowIfFail();
        ImageSource.Backed backed = Assert.IsType<ImageSource.Backed>(source);
        using SKImage first = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
        using SKImage last = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
        using (SKPixmap mapped = Assert.IsType<SKPixmap>(last.PeekPixels(), exactMatch: false))
            Assert.Equal(storage.Contents, mapped.GetPixels());

        source.Dispose();
        first.Dispose();

        Assert.Equal(0, owner.Disposed);
        Assert.Equal(Enumerable.Range(0, s_size.Height).SelectMany(at => new ArraySegment<byte>(stored, at * (int)stride, row)), Stored(last, 4));
        last.Dispose();
        Assert.Equal(1, owner.Disposed);
    }

    [Fact]
    public void AFormatWithoutASkiaEncodingIsRefusedAndItsOwnerLetGo() {
        IMTLDevice device = GraphiteDevice.Shared.ThrowIfFail().Device;
        using IMTLTexture depth = Private(device, MTLPixelFormat.R32Float, MTLTextureUsage.ShaderRead, new byte[sizeof(float) * s_size.Width * s_size.Height]);
        using Owner owner = new();

        Fin<ImageSource> refused = MetalImages.Backed(depth, owner);

        Expect.FailedReason(refused, SkiaReason.Unfit);
        Assert.Equal(1, owner.Disposed);
    }

    [Theory]
    [InlineData(MTLPixelFormat.RGBA8Unorm, 4)]
    [InlineData(MTLPixelFormat.BGRA8Unorm, 4)]
    [InlineData(MTLPixelFormat.RGBA16Float, 8)]
    public void AGraphiteOpenWrapsASampledTextureAndReadsBackOneItCannotSample(MTLPixelFormat format, int texel) {
        GraphiteDevice shared = GraphiteDevice.Shared.ThrowIfFail();
        PaintDevice.Graphite device = new(shared.Recorder);
        byte[] texels = Texels(s_size.Width * texel);
        using IMTLTexture sampled = Private(shared.Device, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite, texels);
        using IMTLTexture written = Private(shared.Device, format, MTLTextureUsage.ShaderWrite, texels);
        using Owner first = new();
        using Owner second = new();
        using ImageSource wrapping = MetalImages.Backed(sampled, first).ThrowIfFail();
        using ImageSource reading = MetalImages.Backed(written, second).ThrowIfFail();

        using SKImage wrapped = Assert.IsType<ImageSource.Backed>(wrapping).Open(device).ThrowIfFail();
        using SKImage read = Assert.IsType<ImageSource.Backed>(reading).Open(device).ThrowIfFail();

        Assert.True(wrapped.IsTextureBacked);
        Assert.False(read.IsTextureBacked);
        Assert.Equal(texels, Stored(read, texel));
    }

    // --- [FIXTURES]

    private static byte[] Texels(int stride) => [.. Enumerable.Range(0, stride * s_size.Height).Select(static at => byte.CreateTruncating(at * 7))];

    private static MTLTextureDescriptor Descriptor(MTLPixelFormat format, MTLTextureUsage usage, MTLStorageMode storage)
        => new() { PixelFormat = format, Width = (nuint)s_size.Width, Height = (nuint)s_size.Height, StorageMode = storage, Usage = usage };

    private static IMTLTexture Private(IMTLDevice device, MTLPixelFormat format, MTLTextureUsage usage, byte[] texels) {
        using MTLTextureDescriptor descriptor = Descriptor(format, usage, MTLStorageMode.Private);
        using IMTLBuffer? upload = device.CreateBuffer(texels, MTLResourceOptions.StorageModeShared);
        Assert.NotNull(upload);
        using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(device.CreateCommandQueue(), exactMatch: false);
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
        using IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(commands.BlitCommandEncoder, exactMatch: false);
        IMTLTexture texture = Assert.IsType<IMTLTexture>(device.CreateTexture(descriptor), exactMatch: false);
        try {
            blit.CopyFromBuffer(upload, 0, (nuint)texels.Length / descriptor.Height, 0, new MTLSize(s_size.Width, s_size.Height, 1), texture, 0, 0, default);
            blit.EndEncoding();
            commands.Commit();
            commands.WaitUntilCompleted();
            Assert.Equal(MTLCommandBufferStatus.Completed, commands.Status);
            return texture;
        } catch {
            texture.Dispose();
            throw;
        }
    }

    private static byte[] Stored(SKImage image, int texel) {
        using SKPixmap pixels = Assert.IsType<SKPixmap>(image.PeekPixels(), exactMatch: false);
        return [.. Enumerable.Range(0, pixels.Height).SelectMany(row => pixels.GetPixelSpan().Slice(row * pixels.RowBytes, pixels.Width * texel).ToArray())];
    }
}
