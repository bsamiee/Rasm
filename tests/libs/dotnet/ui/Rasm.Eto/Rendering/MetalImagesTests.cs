using System.Runtime.InteropServices;
using Metal;
using Rasm.Eto.Panes;
using Rasm.Eto.Rendering;
using Rasm.Skia;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Testing;
using SkiaSharp;
using Xunit;

namespace Rasm.Eto.Tests.Rendering;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MetalImagesTests {
    private sealed class Owner : IDisposable {
        internal int Disposed { get; private set; }

        public void Dispose() => Disposed++;
    }

    private static readonly SKSizeI s_size = new(29, 17);

    [Theory]
    [InlineData(MTLPixelFormat.RGBA8Unorm, 4)]
    [InlineData(MTLPixelFormat.BGRA8Unorm, 4)]
    [InlineData(MTLPixelFormat.RGB10A2Unorm, 4)]
    [InlineData(MTLPixelFormat.RGBA16Float, 8)]
    [InlineData(MTLPixelFormat.RGBA32Float, 16)]
    public void APrivateTextureOpensOnTheCpuWithItsExactTexelsFromOneCopy(MTLPixelFormat format, int texel) {
        IMTLDevice device = GraphiteDevice.Shared.ThrowIfFail().Device;
        byte[] texels = [.. Enumerable.Range(0, texel * s_size.Width * s_size.Height).Select(static at => byte.CreateTruncating(at * 7))];
        using IMTLTexture texture = Private(device, format, MTLTextureUsage.ShaderRead, texels, texel);
        using ImageSource source = MetalImages.Backed(texture, new Owner()).ThrowIfFail();
        ImageSource.Backed backed = Assert.IsType<ImageSource.Backed>(source);

        using SKImage first = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
        using SKImage second = backed.Open(new PaintDevice.Raster()).ThrowIfFail();

        Assert.Equal(texels, Stored(first, texel));
        using SKPixmap one = Assert.IsType<SKPixmap>(first.PeekPixels(), exactMatch: false);
        using SKPixmap other = Assert.IsType<SKPixmap>(second.PeekPixels(), exactMatch: false);
        Assert.Equal(one.GetPixels(), other.GetPixels());
    }

    [Fact]
    public void TheOwnerIsLetGoOnceAfterTheSourceAndEveryImage() {
        IMTLDevice device = GraphiteDevice.Shared.ThrowIfFail().Device;
        using IMTLTexture texture = Private(device, MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead, new byte[4 * s_size.Width * s_size.Height], 4);
        Owner owner = new();
        ImageSource source = MetalImages.Backed(texture, owner).ThrowIfFail();
        ImageSource.Backed backed = Assert.IsType<ImageSource.Backed>(source);
        SKImage first = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
        SKImage second = backed.Open(new PaintDevice.Raster()).ThrowIfFail();

        source.Dispose();
        first.Dispose();
        int early = owner.Disposed;
        second.Dispose();

        Assert.Equal((0, 1), (early, owner.Disposed));
    }

    [Fact]
    public void AFormatWithoutASkiaEncodingIsRefusedAndItsOwnerLetGo() {
        IMTLDevice device = GraphiteDevice.Shared.ThrowIfFail().Device;
        using IMTLTexture depth = Private(device, MTLPixelFormat.R32Float, MTLTextureUsage.ShaderRead, new byte[4 * s_size.Width * s_size.Height], 4);
        Owner owner = new();

        Fin<ImageSource> refused = MetalImages.Backed(depth, owner);

        Expect.FailedReason(refused, SkiaReason.Unfit);
        Assert.Equal(1, owner.Disposed);
    }

    [Theory]
    [InlineData(MTLTextureUsage.ShaderRead, true)]
    [InlineData(MTLTextureUsage.ShaderWrite, false)]
    public void AGraphiteOpenSamplesAReadableTextureAndCopiesAnyOther(MTLTextureUsage usage, bool sampled) {
        GraphiteDevice shared = GraphiteDevice.Shared.ThrowIfFail();
        using IMTLTexture texture = Private(shared.Device, MTLPixelFormat.RGBA8Unorm, usage, new byte[4 * s_size.Width * s_size.Height], 4);
        using ImageSource source = MetalImages.Backed(texture, new Owner()).ThrowIfFail();

        using SKImage image = Assert.IsType<ImageSource.Backed>(source).Open(new PaintDevice.Graphite(shared.Recorder)).ThrowIfFail();

        Assert.Equal(sampled, image.IsTextureBacked);
    }

    // --- [FIXTURES]

    private static IMTLTexture Private(IMTLDevice device, MTLPixelFormat format, MTLTextureUsage usage, byte[] texels, int texel) {
        using MTLTextureDescriptor descriptor = new() {
            PixelFormat = format, Width = (nuint)s_size.Width, Height = (nuint)s_size.Height, StorageMode = MTLStorageMode.Private, Usage = usage,
        };
        IMTLTexture texture = Assert.IsType<IMTLTexture>(device.CreateTexture(descriptor), exactMatch: false);
        using IMTLBuffer upload = Assert.IsType<IMTLBuffer>(device.CreateBuffer((nuint)texels.Length, MTLResourceOptions.StorageModeShared), exactMatch: false);
        Marshal.Copy(texels, 0, upload.Contents, texels.Length);
        using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(device.CreateCommandQueue(), exactMatch: false);
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
        using IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(commands.BlitCommandEncoder, exactMatch: false);
        blit.CopyFromBuffer(upload, 0, (nuint)(s_size.Width * texel), 0, new MTLSize(s_size.Width, s_size.Height, 1), texture, 0, 0, default);
        blit.EndEncoding();
        commands.Commit();
        commands.WaitUntilCompleted();
        Assert.Equal(MTLCommandBufferStatus.Completed, commands.Status);
        return texture;
    }

    private static byte[] Stored(SKImage image, int texel) {
        using SKPixmap pixels = Assert.IsType<SKPixmap>(image.PeekPixels(), exactMatch: false);
        byte[] shown = pixels.GetPixelSpan().ToArray();
        return [.. Enumerable.Range(0, pixels.Height).SelectMany(row => shown.AsSpan(row * pixels.RowBytes, pixels.Width * texel).ToArray())];
    }
}
