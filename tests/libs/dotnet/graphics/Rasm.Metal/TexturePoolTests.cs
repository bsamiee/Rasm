using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class TexturePoolTests {

    // --- [BOUNDS_AND_FOLDING]

    [TestMethod]
    public void FoldedAndBoundedEnforceMetalTextureExtentLimits() {
        PixelExtent folded = TexturePool.Folded(TexturePool.MaximumExtent + 5).ThrowIfFail();
        Assert.AreEqual(TexturePool.MaximumExtent, folded.Width);
        Assert.AreEqual(2, folded.Height);

        PixelExtent max = PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent).ThrowIfFail();
        Assert.AreEqual(max, TexturePool.Bounded(max).ThrowIfFail());

        PixelExtent oversize = PixelExtent.Validated(TexturePool.MaximumExtent + 1, 1).ThrowIfFail();
        PassEncoderTests.AssertFailedReason(TexturePool.Bounded(oversize), MetalReason.Oversize);
        PassEncoderTests.AssertFailedReason(TexturePool.Folded(int.MaxValue), MetalReason.Oversize);
    }

    // --- [LEASE_LIFECYCLE]

    [TestMethod]
    public void TextureLeaseTransitionsCacheHitVolatileNonVolatileAndDroppedDisposal() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        using TexturePool pool = new(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        TextureKey key = TextureKey.Pass(42);

        TextureLease first = new(pool);
        Assert.IsTrue(first.Found(key).IsNone);
        IMTLTexture created = first.Made(key, pool.Persistent(extent, 4).ThrowIfFail());
        _ = first.Began();
        _ = first.Completed(succeeded: true);
        using IMTLTexture reference = pool.Persistent(extent, 4).ThrowIfFail();
        _ = reference.SetPurgeableState(MTLPurgeableState.Volatile);
        Assert.AreEqual(reference.SetPurgeableState(MTLPurgeableState.KeepCurrent), created.SetPurgeableState(MTLPurgeableState.KeepCurrent));

        TextureLease second = new(pool);
        Option<IMTLTexture> hit = second.Found(key);
        Assert.AreSame(created, hit.IfNone(static () => throw new InvalidOperationException()));
        Assert.AreEqual(MTLPurgeableState.NonVolatile, created.SetPurgeableState(MTLPurgeableState.KeepCurrent));
        Assert.IsTrue(second.Dropped(joined: true).IsSome);
        Assert.IsTrue(second.Dropped(joined: true).IsNone);

        TextureKey failedKey = TextureKey.Pass(99);
        TextureLease failed = new(pool);
        _ = failed.Made(failedKey, pool.Persistent(extent, 4).ThrowIfFail());
        _ = failed.Began();
        _ = failed.Completed(succeeded: false);
        Assert.IsTrue(new TextureLease(pool).Found(failedKey).IsNone);
    }

    // --- [CROPPED_FRAME_UPLOAD]

    [TestMethod]
    public void UploadedPixelFrameHonorsCropOriginAndExtentAndDigestDistinguishesOffsets() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent size = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        Vector4 leftPixel = new(1f, 0.25f, 0.5f, 1f);
        Vector4 rightPixel = new(0.25f, 0.75f, 1f, 0.5f);
        PixelFrame offsetA = new(new Point(1, 1), size, extent, new PixelContent.Colors(AlphaConvention.Associated), block => new[] { leftPixel, rightPixel }.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));
        PixelFrame offsetB = new(new Point(2, 0), size, extent, new PixelContent.Colors(AlphaConvention.Associated), block => new[] { leftPixel, rightPixel }.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));

        Assert.AreNotEqual(TexturePool.Digest(offsetA), TexturePool.Digest(offsetB), "Digest must distinguish identical pixels at different crop origins");

        using TexturePool pool = new(device);
        using IMTLTexture uploaded = pool.Uploaded(offsetA).ThrowIfFail();
        Assert.AreEqual((nuint)extent.Width, uploaded.Width);
        Assert.AreEqual((nuint)extent.Height, uploaded.Height);

        Vector4[] texels = PassEncoderTests.Read(uploaded, extent);
        Assert.AreEqual(Vector4.Zero, texels[0]);
        Assert.AreEqual(leftPixel, texels[1 * 4 + 1]);
        Assert.AreEqual(rightPixel, texels[1 * 4 + 2]);
        Assert.AreEqual(Vector4.Zero, texels[1 * 4 + 3]);

        PixelFrame rendered = PassEncoder.Rendered(PixelPass.Of(offsetA), extent).Run();
        Assert.AreEqual(extent, rendered.Extent);
        Assert.AreEqual(leftPixel, rendered.View.Span[1, 1]);
        Assert.AreEqual(rightPixel, rendered.View.Span[1, 2]);
        Assert.AreEqual(Vector4.Zero, rendered.View.Span[0, 0]);
    }
}
