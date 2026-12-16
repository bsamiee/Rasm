using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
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
        PassEncoderTests.AssertFailedReason(TexturePool.Bounded(oversize), MetalReason.Oversize);
        PassEncoderTests.AssertFailedReason(TexturePool.Folded(int.MaxValue), MetalReason.Oversize);
    }

    // --- [CLAIM_LIFECYCLE]

    [Fact]
    public void PoolClaimTransitionsCacheHitVolatileNonVolatileAndDroppedDisposal() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.NotNull(device);
        using TexturePool pool = new(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        TextureKey key = TextureKey.Pass(42);

        PoolClaim first = new(pool);
        Assert.True(first.Found(key).IsNone);
        IMTLTexture created = first.Made(key, pool.Persistent(extent, 4).ThrowIfFail());
        _ = first.Began();
        _ = first.Completed(succeeded: true);
        using IMTLTexture reference = pool.Persistent(extent, 4).ThrowIfFail();
        _ = reference.SetPurgeableState(MTLPurgeableState.Volatile);
        Assert.Equal(reference.SetPurgeableState(MTLPurgeableState.KeepCurrent), created.SetPurgeableState(MTLPurgeableState.KeepCurrent));

        PoolClaim second = new(pool);
        Option<IMTLTexture> hit = second.Found(key);
        Assert.Same(created, hit.IfNone(static () => throw new InvalidOperationException()));
        Assert.Equal(MTLPurgeableState.NonVolatile, created.SetPurgeableState(MTLPurgeableState.KeepCurrent));
        Assert.True(second.Dropped(joined: true).IsSome);
        Assert.True(second.Dropped(joined: true).IsNone);

        TextureKey failedKey = TextureKey.Pass(99);
        PoolClaim failed = new(pool);
        _ = failed.Made(failedKey, pool.Persistent(extent, 4).ThrowIfFail());
        _ = failed.Began();
        _ = failed.Completed(succeeded: false);
        Assert.True(new PoolClaim(pool).Found(failedKey).IsNone);
    }

    // --- [LEASES]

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

    // --- [CROPPED_FRAME_UPLOAD]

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
