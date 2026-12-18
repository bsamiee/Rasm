#if !WINDOWS
using System.Runtime.Versioning;
using CsCheck;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.Testing;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using SkiaSharp;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Panes;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class MetalImagesTests {
    private static readonly Gen<(TextureShape Shape, int Texel, byte[] Texels)> s_images =
        from encoding in Gen.OneOfConst(
            (Format: MTLPixelFormat.RGBA8Unorm, Texel: 4), (Format: MTLPixelFormat.BGRA8Unorm, Texel: 4), (Format: MTLPixelFormat.RGB10A2Unorm, Texel: 4),
            (Format: MTLPixelFormat.RGBA16Float, Texel: 8), (Format: MTLPixelFormat.RGBA32Float, Texel: 16))
        from width in Gen.Int[1, 61]
        from height in Gen.Int[1, 47]
        from texels in Gen.Byte.Array[encoding.Texel * width * height]
        select (new TextureShape(PixelExtent.Validated(width, height).ThrowIfFail(), encoding.Format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite),
            encoding.Texel, texels);

    [Fact]
    public Task APrivateTextureOpensOnTheCpuWithItsExactTexelsFromOneReadBack()
        => RhinoHost.RunAsync(RhinoHost.Native(IO.lift(() => s_images.Sample(static image => {
            PassEncoder encoder = PassEncoder.Default.Run();
            using TextureLease lease = Private(encoder, image.Shape, image.Texels);
            using ImageSource source = MetalImages.Backed(lease).ThrowIfFail();
            ImageSource.Backed backed = Assert.IsType<ImageSource.Backed>(source);
            using SKImage first = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
            using SKImage second = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
            Assert.Equal((image.Shape.Extent.Width, image.Shape.Extent.Height), (first.Width, first.Height));
            Assert.Equal(Address(first), Address(second));
            Shown(first, image.Texels, image.Shape.Extent.Width * image.Texel);
        }, iter: 24))));

    [Fact]
    public Task AMappedTextureOpensInPlaceAndKeepsItsTexelsUntilItsLastImageReleases()
        => RhinoHost.RunAsync(RhinoHost.Native(IO.lift(() => {
            TextureShape shape = new(PixelExtent.Validated(37, 23).ThrowIfFail(), MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead);
            int rowBytes = shape.Extent.Width * SKColorType.Rgba8888.GetBytesPerPixel();
            Gen<byte[]> texels = Gen.Byte.Array[rowBytes * shape.Extent.Height];
            texels.Select(texels).Where(static pair => !pair.Item1.AsSpan().SequenceEqual(pair.Item2)).Sample((first, later) => {
                TexturePool pool = PassEncoder.Default.Run().Textures;
                NativeHandle allocation = Released(pool.Leased(shape, first, rowBytes).ThrowIfFail());
                TextureLease lease = pool.Leased(shape, first, rowBytes).ThrowIfFail();
                Assert.Equal(allocation, lease.Texture.Handle);
                ImageSource source = MetalImages.Backed(lease).ThrowIfFail();
                using SKImage image = Assert.IsType<ImageSource.Backed>(source).Open(new PaintDevice.Raster()).ThrowIfFail();
                IMTLBuffer mapped = Assert.IsType<IMTLBuffer>(lease.Texture.Buffer, exactMatch: false);
                Assert.Equal(mapped.Contents + (nint)lease.Texture.BufferOffset, Address(image));
                lease.Dispose();
                source.Dispose();
                using TextureLease replacement = pool.Leased(shape, later, rowBytes).ThrowIfFail();
                Assert.NotEqual(allocation, replacement.Texture.Handle);
                Shown(image, first, rowBytes);
            }, iter: 8, threads: 1);
        })));

    [Theory]
    [InlineData(MTLPixelFormat.RGBA8Unorm, 4)]
    [InlineData(MTLPixelFormat.BGRA8Unorm, 4)]
    [InlineData(MTLPixelFormat.RGBA16Float, 8)]
    public Task AGraphiteOpenWrapsASampledTextureAndReadsBackOneItCannotSample(MTLPixelFormat format, int texel)
        => RhinoHost.RunAsync(RhinoHost.Native(IO.lift(() => {
            PassEncoder encoder = PassEncoder.Default.Run();
            PaintDevice device = new PaintDevice.Graphite(GraphiteDevice.Shared.ThrowIfFail().Recorder);
            TextureShape shape = new(PixelExtent.Validated(29, 17).ThrowIfFail(), format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);
            byte[] texels = [.. Enumerable.Range(0, texel * shape.Extent.Width * shape.Extent.Height).Select(static at => byte.CreateTruncating(at))];
            using TextureLease sampled = Private(encoder, shape, texels);
            using TextureLease written = Private(encoder, shape with { Usage = MTLTextureUsage.ShaderWrite }, texels);
            using ImageSource wrapping = MetalImages.Backed(sampled).ThrowIfFail();
            using ImageSource reading = MetalImages.Backed(written).ThrowIfFail();
            using SKImage wrapped = Assert.IsType<ImageSource.Backed>(wrapping).Open(device).ThrowIfFail();
            using SKImage read = Assert.IsType<ImageSource.Backed>(reading).Open(device).ThrowIfFail();
            Assert.True(wrapped.IsTextureBacked);
            Assert.False(read.IsTextureBacked);
            Shown(read, texels, shape.Extent.Width * texel);
        })));

    [Fact]
    public Task AFormatWithoutASkiaEncodingIsRefusedBeforeAnyRead()
        => RhinoHost.RunAsync(RhinoHost.Native(IO.lift(() => {
            PassEncoder encoder = PassEncoder.Default.Run();
            using TextureLease depth = encoder.Textures.Leased(new TextureShape(PixelExtent.Validated(8, 8).ThrowIfFail(), MTLPixelFormat.R32Float, MTLTextureUsage.ShaderRead))
                .ThrowIfFail();
            Expect.FailedReason(MetalImages.Backed(depth), RhinoReason.Unsupported);
        })));

    private static TextureLease Private(PassEncoder encoder, TextureShape shape, byte[] texels) {
        using TextureLease upload = encoder.Textures.Leased(shape with { Usage = MTLTextureUsage.ShaderRead }, texels, texels.Length / shape.Extent.Height).ThrowIfFail();
        TextureLease target = encoder.Textures.Leased(shape).ThrowIfFail();
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(encoder.Queue.CommandBuffer(), exactMatch: false);
        using IMTLBlitCommandEncoder blit = Assert.IsType<IMTLBlitCommandEncoder>(commands.BlitCommandEncoder, exactMatch: false);
        MTLRegion region = MTLRegion.Create2D(0, 0, shape.Extent.Width, shape.Extent.Height);
        blit.CopyFromTexture(upload.Texture, 0, 0, region.Origin, region.Size, target.Texture, 0, 0, region.Origin);
        blit.EndEncoding();
        commands.Commit();
        commands.WaitUntilCompleted();
        Assert.Equal(MTLCommandBufferStatus.Completed, commands.Status);
        return target;
    }

    private static NativeHandle Released(TextureLease lease) {
        using (lease)
            return lease.Texture.Handle;
    }

    private static nint Address(SKImage image) {
        using SKPixmap pixels = Assert.IsType<SKPixmap>(image.PeekPixels(), exactMatch: false);
        return pixels.GetPixels();
    }

    private static void Shown(SKImage image, byte[] texels, int rowBytes) {
        using SKPixmap pixels = Assert.IsType<SKPixmap>(image.PeekPixels(), exactMatch: false);
        byte[] shown = pixels.GetPixelSpan().ToArray();
        Assert.All(Enumerable.Range(0, pixels.Height), row =>
            Assert.Equal(texels.AsSpan(row * rowBytes, rowBytes), shown.AsSpan(row * pixels.RowBytes, rowBytes)));
    }
}
#endif
