#if !WINDOWS
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CsCheck;
using Metal;
using ObjCRuntime;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.Eto.Panes;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using SkiaSharp;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Panes;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class MetalImagesTests {
    private static readonly Gen<(TextureShape Shape, int Texel, byte[] Texels)> s_images =
        from encoding in Gen.OneOf(
            (Format: MTLPixelFormat.RGBA8Unorm, Texel: 4), (Format: MTLPixelFormat.BGRA8Unorm, Texel: 4), (Format: MTLPixelFormat.RGB10A2Unorm, Texel: 4),
            (Format: MTLPixelFormat.RGBA16Float, Texel: 8), (Format: MTLPixelFormat.RGBA32Float, Texel: 16))
        from width in Gen.Int[1, 61]
        from height in Gen.Int[1, 47]
        from texels in Gen.Byte.Array[encoding.Texel * width * height]
        select (new TextureShape(Imaging.Pixels.PixelExtent.Validated(width, height).ThrowIfFail(), encoding.Format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite),
            encoding.Texel, texels);

    [Fact]
    public Task APrivateTextureOpensOnTheCpuWithItsExactTexelsFromOneReadBack()
        => RhinoHost.RunAsync(RhinoHost.Native(MetalRenderer.Default.Bind(static renderer => IO.lift(() => s_images.Sample(image => {
            using TextureLease lease = Private(renderer, image.Shape, image.Texels);
            using ImageSource source = MetalImages.Backed(lease).ThrowIfFail();
            ImageSource.Backed backed = Assert.IsType<ImageSource.Backed>(source);
            using SKImage first = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
            using SKImage second = backed.Open(new PaintDevice.Raster()).ThrowIfFail();
            Assert.Equal((image.Shape.Extent.Width, image.Shape.Extent.Height), (first.Width, first.Height));
            Assert.Equal(Address(first), Address(second));
            Shown(first, image.Texels, image.Shape.Extent.Width * image.Texel);
        }, iter: 24)))));

    [Fact]
    public Task AMappedTextureOpensInPlaceAndKeepsItsTexelsUntilItsLastImageReleases()
        => RhinoHost.RunAsync(RhinoHost.Native(
            from renderer in MetalRenderer.Default
            from size in IO.lift(static () => Imaging.Pixels.PixelExtent.Validated(37, 23))
            let pool = renderer.Textures
            from checkedImage in IO.lift(() => {
                TextureShape shape = new(size, MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead);
                int rowBytes = shape.Extent.Width * SKColorType.Rgba8888.GetBytesPerPixel();
                Gen<byte[]> texels = Gen.Byte.Array[rowBytes * shape.Extent.Height];
                texels.Select(texels).Where(static pair => !pair.Item1.AsSpan().SequenceEqual(pair.Item2)).Sample((first, later) => {
                    NativeHandle allocation = Released(pool.Leased(shape, new ReadOnlySpan2D<byte>(first, shape.Extent.Height, rowBytes)).ThrowIfFail());
                    TextureLease lease = pool.Leased(shape, new ReadOnlySpan2D<byte>(first, shape.Extent.Height, rowBytes)).ThrowIfFail();
                    Assert.Equal(allocation, lease.Texture.Handle);
                    ImageSource source = MetalImages.Backed(lease).ThrowIfFail();
                    using SKImage image = Assert.IsType<ImageSource.Backed>(source).Open(new PaintDevice.Raster()).ThrowIfFail();
                    IMTLBuffer mapped = Assert.IsType<IMTLBuffer>(lease.Texture.Buffer, exactMatch: false);
                    Assert.Equal(mapped.Contents + (nint)lease.Texture.BufferOffset, Address(image));
                    lease.Dispose();
                    source.Dispose();
                    using TextureLease replacement = pool.Leased(shape, new ReadOnlySpan2D<byte>(later, shape.Extent.Height, rowBytes)).ThrowIfFail();
                    Assert.NotEqual(allocation, replacement.Texture.Handle);
                    Shown(image, first, rowBytes);
                }, iter: 8, threads: 1);
            })
            select unit));

    public static TheoryData<MTLPixelFormat, int> SampledFormats
        => new() {
            { MTLPixelFormat.RGBA8Unorm, 4 },
            { MTLPixelFormat.BGRA8Unorm, 4 },
            { MTLPixelFormat.RGBA16Float, 8 },
        };

    [Theory]
    [MemberData(nameof(SampledFormats))]
    public Task AGraphiteOpenWrapsASampledTextureAndReadsBackOneItCannotSample(MTLPixelFormat format, int texel)
        => RhinoHost.RunAsync(RhinoHost.Native((
            from renderer in MetalRenderer.Default
            from shared in IO.lift(static () => GraphiteDevice.Shared)
            from size in IO.lift(static () => Imaging.Pixels.PixelExtent.Validated(29, 17))
            let device = new PaintDevice.Graphite(shared.Recorder)
            let shape = new TextureShape(size, format, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite)
            let texels = Enumerable.Range(0, texel * size.Width * size.Height).Select(static at => byte.CreateTruncating(at)).ToArray()
            from sampled in use(() => Private(renderer, shape, texels))
            from written in use(() => Private(renderer, shape with { Usage = MTLTextureUsage.ShaderWrite }, texels))
            from wrapping in use(IO.lift(() => MetalImages.Backed(sampled)))
            from reading in use(IO.lift(() => MetalImages.Backed(written)))
            from wrapped in use(IO.lift(() => Assert.IsType<ImageSource.Backed>(wrapping).Open(device)))
            from read in use(IO.lift(() => Assert.IsType<ImageSource.Backed>(reading).Open(device)))
            from checkedImage in IO.lift(() => {
                Assert.True(wrapped.IsTextureBacked);
                Assert.False(read.IsTextureBacked);
                Shown(read, texels, size.Width * texel);
            })
            select unit).Bracket()));

    [Fact]
    public Task AFormatWithoutASkiaEncodingIsRefusedBeforeAnyRead()
        => RhinoHost.RunAsync(RhinoHost.Native((
            from renderer in MetalRenderer.Default
            from size in IO.lift(Imaging.Pixels.PixelExtent.Validated(8, 8))
            let shape = new TextureShape(size, MTLPixelFormat.R32Float, MTLTextureUsage.ShaderRead)
            from depth in use(IO.lift(renderer.Textures.Leased(shape)))
            select Expect.FailedReason(MetalImages.Backed(depth), RhinoReason.Unsupported)).Bracket()));

    private static TextureLease Private(MetalRenderer renderer, TextureShape shape, byte[] texels) {
        using TextureLease upload = renderer.Textures.Leased(shape with { Usage = MTLTextureUsage.ShaderRead },
            new ReadOnlySpan2D<byte>(texels, shape.Extent.Height, texels.Length / shape.Extent.Height)).ThrowIfFail();
        TextureLease target = renderer.Textures.Leased(shape).ThrowIfFail();
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(renderer.Queue.CommandBuffer(), exactMatch: false);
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
