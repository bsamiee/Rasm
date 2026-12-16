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
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        using TexturePool pool = new(host.Device);
        PixelFrame first = new(default, extent, extent, colors, PixelSamples.Fill(a));
        PixelFrame second = new(default, extent, extent, colors, PixelSamples.Fill(b));

        Fin<TextureLease>[] active = await Fixtures.TogetherAsync(
            () => Task.FromResult(pool.Leased(first)),
            () => Task.FromResult(pool.Leased(second)));
        try {
            Assert.Equal(a, PassEncoderTests.Read(active[0].ThrowIfFail().Texture, extent));
            Assert.Equal(b, PassEncoderTests.Read(active[1].ThrowIfFail().Texture, extent));
        } finally {
            toSeq(active).Iter(static result => result.IfSucc(static lease => lease.Dispose()));
        }
    }

    [Fact]
    public void UploadingAClippedWindowClearsTheOldCanvasAndUsesTheVisibleSourceTexels() {
        PixelExtent canvas = PixelExtent.Validated(5, 4).ThrowIfFail();
        PixelExtent crop = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Straight);
        Vector4[] source = PixelSamples.Create(crop.Width, crop.Height, static sample => new Vector4(sample.X + 1f, sample.Y + 1f, 0.5f, 0.25f));
        Vector4[] prior = PixelSamples.Create(canvas.Width, canvas.Height, static _ => Vector4.One);
        using IMTLTexture texture = PassEncoderTests.Texture(host.Device, canvas, prior);

        Gen.Int[-2, 4].Select(Gen.Int[-1, 3]).Sample((x, y) => {
            PixelFrame frame = new(new Point(x, y), crop, canvas, colors, PixelSamples.Fill(source));
            Vector4[] expected = PixelSamples.Create(canvas.Width, canvas.Height, sample =>
                (sample.X - x, sample.Y - y) is ( >= 0 and < 3, >= 0 and < 2)
                    ? new Vector4((sample.X - x + 1) * 0.25f, (sample.Y - y + 1) * 0.25f, 0.125f, 0.25f)
                    : Vector4.Zero);

            _ = TexturePool.Written(texture, frame).ThrowIfFail();

            Assert.Equal(expected, PassEncoderTests.Read(texture, canvas));
        }, iter: 35, threads: 1);
    }
}
