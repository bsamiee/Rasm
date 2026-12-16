using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TexturePoolTests {

    // --- [BOUNDS_AND_FOLDING]

    [Fact]
    public void FoldedAndBoundedEnforceMetalTextureExtentLimits() {
        PixelExtent folded = TexturePool.Folded(TexturePool.MaximumExtent + 5).ThrowIfFail();
        Assert.Equal(TexturePool.MaximumExtent, folded.Width);
        Assert.Equal(2, folded.Height);

        PixelExtent max = PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail();
        Assert.Equal(max, TexturePool.Bounded(max).ThrowIfFail());

        PixelExtent oversize = PixelExtent.Validated(TexturePool.MaximumExtent + 1, 1).ThrowIfFail();
        Expect.FailedReason(TexturePool.Bounded(oversize), MetalReason.Oversize);
        Expect.FailedReason(TexturePool.Folded(int.MaxValue), MetalReason.Oversize);
    }

    [Fact]
    public void LeasesOfOneShapeNeverShareAndAReturnedOrLentTextureGoesWhereItsLeaseStates() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        using TexturePool pool = new(device);
        TextureShape shape = new(PixelExtent.Validated(8, 8).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget);

        TextureLease first = pool.Leased(shape).ThrowIfFail();
        using TextureLease second = pool.Leased(shape).ThrowIfFail();
        Assert.NotEqual(first.Texture.Handle, second.Texture.Handle);
        ObjCRuntime.NativeHandle returned = first.Texture.Handle;
        first.Dispose();
        using TextureLease third = pool.Leased(shape).ThrowIfFail();
        Assert.Equal(returned, third.Texture.Handle);

        using IMTLTexture lent = pool.Persistent(shape.Extent, 4).ThrowIfFail();
        TextureLease borrowed = TextureLease.Lent(lent).ThrowIfFail();
        borrowed.Dispose();
        using TextureLease fourth = pool.Leased(shape).ThrowIfFail();
        Assert.NotEqual(lent.Handle, fourth.Texture.Handle);
    }

    [Fact]
    public void ThePoolCannotReuseARetainedTextureOrReviveItsLastRelease() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        using TexturePool pool = new(device);
        TextureShape shape = new(PixelExtent.Validated(5, 3).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        TextureLease owner = pool.Leased(shape).ThrowIfFail();
        ObjCRuntime.NativeHandle original = owner.Texture.Handle;
        TextureLease[] readers = [.. Enumerable.Range(0, 16).AsParallel().Select(_ => owner.Retain().ToSeq().Single())];
        owner.Dispose();
        using TextureLease other = pool.Leased(shape).ThrowIfFail();
        Assert.NotEqual(original, other.Texture.Handle);
        readers.AsParallel().ForAll(static reader => reader.Dispose());
        owner.Dispose();
        Assert.True(owner.Retain().IsNone);
        using TextureLease returned = pool.Leased(shape).ThrowIfFail();
        using TextureLease distinct = pool.Leased(shape).ThrowIfFail();
        Assert.Equal(original, returned.Texture.Handle);
        Assert.NotEqual(original, distinct.Texture.Handle);
    }

    [Fact]
    public void UploadedPixelFrameHonorsCropOriginAndExtentAndDigestDistinguishesOffsets() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        PixelExtent size = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        Vector4 leftPixel = new(1f, 0.25f, 0.5f, 1f);
        Vector4 rightPixel = new(0.25f, 0.75f, 1f, 0.5f);
        PixelFrame offsetA = new(new Point(1, 1), size, extent, new PixelContent.Colors(AlphaConvention.Associated), block => new[] { leftPixel, rightPixel }.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));
        PixelFrame offsetB = new(new Point(2, 0), size, extent, new PixelContent.Colors(AlphaConvention.Associated), block => new[] { leftPixel, rightPixel }.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));

        Assert.NotEqual(TexturePool.Digest(offsetA), TexturePool.Digest(offsetB));

        using TexturePool pool = new(device);
        using IMTLTexture uploaded = pool.Uploaded(offsetA).ThrowIfFail();
        Assert.Equal((nuint)extent.Width, uploaded.Width);
        Assert.Equal((nuint)extent.Height, uploaded.Height);

        Vector4[] texels = PassEncoderTests.Read(uploaded, extent);
        Assert.Equal(Vector4.Zero, texels[0]);
        Assert.Equal(leftPixel, texels[1 * 4 + 1]);
        Assert.Equal(rightPixel, texels[1 * 4 + 2]);
        Assert.Equal(Vector4.Zero, texels[1 * 4 + 3]);

        PixelFrame rendered = PassEncoder.Rendered(PixelPass.Of(offsetA), extent).Run();
        Assert.Equal(extent, rendered.Extent);
        Assert.Equal(leftPixel, rendered.View.Span[1, 1]);
        Assert.Equal(rightPixel, rendered.View.Span[1, 2]);
        Assert.Equal(Vector4.Zero, rendered.View.Span[0, 0]);
    }
}
