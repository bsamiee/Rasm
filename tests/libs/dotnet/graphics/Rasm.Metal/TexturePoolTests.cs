using System.Drawing;
using System.Numerics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Testing;
using Xunit;
using Xunit.Sdk;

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
            Assert.Equal(a, TextureSamples.Read(leases[0].Texture));
            Assert.Equal(b, TextureSamples.Read(leases[1].Texture));
        } finally {
            toSeq(active).Iter(static result => result.IfSucc(static lease => lease.Dispose()));
        }
    }

    [Theory]
    [InlineData(5)]
    [InlineData(7)]
    public void AFixtureRequiresExactlyOneSamplePerTexel(int count) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] pixels = new Vector4[count];

        Assert.Throws<ArgumentOutOfRangeException>(nameof(pixels), () => TextureSamples.Frame(pixels, extent));
        Assert.Throws<ArgumentOutOfRangeException>(nameof(pixels), () => {
            using IMTLTexture texture = TextureSamples.Texture(host.Device, extent, pixels);
        });
    }

    [Theory]
    [InlineData(MTLPixelFormat.RGBA32Float, MTLStorageMode.Private)]
    [InlineData(MTLPixelFormat.RGBA16Float, MTLStorageMode.Shared)]
    public void FloatReadbackRequiresSharedStorageAndMatchingFormat(MTLPixelFormat format, MTLStorageMode storage) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        using IMTLTexture texture = TextureSamples.Allocate(host.Device, extent, format, MTLTextureUsage.ShaderRead, storage);

        Assert.Throws<FailException>(() => TextureSamples.Read(texture));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void UploadingAWholeFrameOnlyPremultipliesStraightColors(bool straight) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = [new(4f, -0.5f, 0.25f, 0.5f), new(-0.125f, 2f, 0.5f, 0f), new(0f, 0.25f, 2f, 1f),
            new(0.5f, 2f, 1f, 0.25f), new(1f, 0.5f, -1f, 0.125f), new(1f, 0f, 0.5f, 0.75f)];
        Vector4[] associated = [new(2f, -0.25f, 0.125f, 0.5f), Vector4.Zero, new(0f, 0.25f, 2f, 1f),
            new(0.125f, 0.5f, 0.25f, 0.25f), new(0.125f, 0.0625f, -0.125f, 0.125f), new(0.75f, 0f, 0.375f, 0.75f)];
        using IMTLTexture texture = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, Vector4.One));
        PixelFrame frame = TextureSamples.Frame(source, extent, new PixelContent.Colors(straight ? AlphaConvention.Straight : AlphaConvention.Associated));

        _ = TexturePool.Written(texture, frame).ThrowIfFail();

        Assert.Equal(straight ? associated : source, TextureSamples.Read(texture));
    }

    [Theory]
    [InlineData(0, 0)]
    [InlineData(1, 1)]
    [InlineData(-2, -1)]
    [InlineData(4, 3)]
    [InlineData(-3, 0)]
    [InlineData(0, 4)]
    [InlineData(int.MinValue, 0)]
    [InlineData(0, int.MaxValue)]
    public void UploadingAWindowClearsTheOldCanvasAndUsesTheVisibleSourceTexels(int x, int y) {
        PixelExtent canvas = PixelExtent.Validated(5, 4).ThrowIfFail();
        PixelExtent crop = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Straight);
        Vector4[] source = PixelSamples.Create(crop.Width, crop.Height, static sample => new Vector4(sample.X + 1f, sample.Y + 1f, 0.5f, 0.25f));
        Vector4[] prior = PixelSamples.Create(canvas.Width, canvas.Height, Vector4.One);
        using IMTLTexture texture = TextureSamples.Texture(host.Device, canvas, prior);

        PixelFrame frame = new(new Point(x, y), crop, canvas, colors, PixelSamples.Fill(source));
        Vector4[] expected = PixelSamples.Create(canvas.Width, canvas.Height, sample => {
            (long u, long v) = ((long)sample.X - x, (long)sample.Y - y);
            return u >= 0 && u < crop.Width && v >= 0 && v < crop.Height
                ? new Vector4((u + 1) * 0.25f, (v + 1) * 0.25f, 0.125f, 0.25f)
                : Vector4.Zero;
        });

        _ = TexturePool.Written(texture, frame).ThrowIfFail();

        Assert.Equal(expected, TextureSamples.Read(texture));
    }
}
