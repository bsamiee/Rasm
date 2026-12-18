using System.Drawing;
using System.Numerics;
using CsCheck;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class TexturePoolTests(TestHost host) {
    [Theory]
    [InlineData(16385, 2)]
    [InlineData(2, 16385)]
    public void LeasingRefusesEitherAxisBeyondTheTextureLimit(int width, int height) {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(width, height).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);

        Expect.FailedReason(pool.Leased(shape), MetalReason.Oversize);
    }

    [Theory]
    [InlineData(16384, 2)]
    [InlineData(2, 16384)]
    public void LeasingAcceptsEitherAxisAtTheTextureLimit(int width, int height) {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(width, height).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);

        using TextureLease lease = pool.Leased(shape).ThrowIfFail();

        Assert.Equal(((nuint)width, (nuint)height), (lease.Texture.Width, lease.Texture.Height));
    }

    [Fact]
    public void ThePoolCannotRecycleATextureUntilItsFinalRetainedReaderReleasesIt() {
        using TexturePool pool = new(host.Device);
        TextureShape shape = new(PixelExtent.Validated(5, 3).ThrowIfFail(), MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        using TextureLease owner = pool.Leased(shape).ThrowIfFail();
        using TextureLease first = owner.Retain().ToSeq().Single();
        using TextureLease last = owner.Retain().ToSeq().Single();
        ObjCRuntime.NativeHandle original = owner.Texture.Handle;
        owner.Dispose();
        first.Dispose();
        owner.Dispose();

        using TextureLease another = pool.Leased(shape).ThrowIfFail();

        Assert.NotEqual(original, another.Texture.Handle);
        last.Dispose();
        Assert.True(owner.Retain().IsNone);
        using TextureLease returned = pool.Leased(shape).ThrowIfFail();
        using TextureLease simultaneous = pool.Leased(shape).ThrowIfFail();
        Assert.Equal(original, returned.Texture.Handle);
        Assert.NotEqual(original, simultaneous.Texture.Handle);
    }

    [Fact]
    public async Task TwoSimultaneousLeasesOfOneShapeHoldIndependentPixels() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] a = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y, 0.25f, 1f));
        Vector4[] b = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.Y + 1f, sample.X + 2f, 0.5f, 1f));
        using TexturePool pool = new(host.Device);
        PixelFrame first = TextureSamples.Frame(a, extent);
        PixelFrame second = TextureSamples.Frame(b, extent);
        TextureLease returned = pool.Leased(first).ThrowIfFail();
        ObjCRuntime.NativeHandle spare = returned.Texture.Handle;
        returned.Dispose();

        Fin<TextureLease>[] active = await Fixtures.TogetherAsync(
            () => Task.FromResult(pool.Leased(first)),
            () => Task.FromResult(pool.Leased(second)));
        try {
            TextureLease[] leases = [.. active.Select(static result => result.ThrowIfFail())];
            _ = Assert.Single(leases, lease => lease.Texture.Handle == spare);
            Assert.Equal(a, TextureSamples.Read(leases[0].Texture, extent));
            Assert.Equal(b, TextureSamples.Read(leases[1].Texture, extent));
        } finally {
            toSeq(active).Iter(static result => result.IfSucc(static lease => lease.Dispose()));
        }
    }

    [Fact]
    public void UploadingAWholeStraightFrameStoresItsColorsPremultiplied() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] straight = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X + 1f, sample.Y + 1f, 0.5f, 0.25f));
        using IMTLTexture texture = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One));
        PixelFrame frame = new(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight), PixelSamples.Fill(straight));

        _ = TexturePool.Written(texture, frame).ThrowIfFail();

        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4((sample.X + 1) * 0.25f, (sample.Y + 1) * 0.25f, 0.125f, 0.25f));
        Assert.Equal(expected, TextureSamples.Read(texture, extent));
    }

    [Fact]
    public void UploadingAClippedWindowClearsTheOldCanvasAndUsesTheVisibleSourceTexels() {
        PixelExtent canvas = PixelExtent.Validated(5, 4).ThrowIfFail();
        PixelExtent crop = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Straight);
        Vector4[] source = PixelSamples.Create(crop.Width, crop.Height, static sample => new Vector4(sample.X + 1f, sample.Y + 1f, 0.5f, 0.25f));
        Vector4[] prior = PixelSamples.Create(canvas.Width, canvas.Height, static _ => Vector4.One);
        using IMTLTexture texture = TextureSamples.Texture(host.Device, canvas, prior);

        Gen.Int[-2, 4].Select(Gen.Int[-1, 3]).Sample((x, y) => {
            PixelFrame frame = new(new Point(x, y), crop, canvas, colors, PixelSamples.Fill(source));
            Vector4[] expected = PixelSamples.Create(canvas.Width, canvas.Height, sample =>
                (sample.X - x, sample.Y - y) is ( >= 0 and < 3, >= 0 and < 2)
                    ? new Vector4((sample.X - x + 1) * 0.25f, (sample.Y - y + 1) * 0.25f, 0.125f, 0.25f)
                    : Vector4.Zero);

            _ = TexturePool.Written(texture, frame).ThrowIfFail();

            Assert.Equal(expected, TextureSamples.Read(texture, canvas));
        }, iter: 35, threads: 1);
    }
}
