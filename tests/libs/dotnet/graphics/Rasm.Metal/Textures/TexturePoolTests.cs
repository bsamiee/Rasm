using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Textures;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TexturePoolTests(TestHost host) {

    // --- [LEASES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void EitherAxisIsLeasedUpToTheTextureLimitOfTheGpuAndRefusedPastIt(bool tall) {
        using TexturePool pool = new(host.Device);

        using TextureLease longest = Leased(pool.LargestSide).ThrowIfFail();

        Assert.Equal((nuint)pool.LargestSide, tall ? longest.Texture.Height : longest.Texture.Width);
        _ = Expect.FailedReason(Leased(pool.LargestSide + 1), MetalReason.Oversize);

        Fin<TextureLease> Leased(int side)
            => PixelExtent.Validated(side, 2).Bind(wide => pool.Leased(new TextureShape(tall ? wide.Transposed : wide, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead)));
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

        _ = Assert.Throws<ObjectDisposedException>(() => owner.Texture);
        _ = Assert.Throws<ObjectDisposedException>(() => first.Detached());
        Assert.Equal(original, last.Texture.Handle);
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
    public void ALoanReturnsItsBackingBufferOnlyAfterTheLastReaderCloses() {
        using TexturePool pool = new(host.Device);
        using BufferLease backing = pool.Leased<uint>([16_777_217, uint.MaxValue]).ThrowIfFail();
        using BufferLease loan = BufferLease.Lent(backing.Buffer, owner: backing);
        using BufferLease reader = loan.Retain().ToSeq().Single();
        loan.Dispose();

        _ = Assert.Throws<ObjectDisposedException>(() => loan.Buffer);
        Assert.True(loan.Retain().IsNone);
        Assert.Equal(backing.Buffer.Handle, reader.Buffer.Handle);
        reader.Dispose();
        _ = Assert.Throws<ObjectDisposedException>(() => backing.Buffer);
    }

    [Fact(Timeout = 15000)]
    public async Task AReaderFirstMapsTheCopyAfterItsWriterClosesAndTheSourceChanges() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, -sample.Y, sample.Index, 0.5f));
        using IMTLTexture texture = TextureSamples.Texture(host.Device, extent, source);
        using TextureLease input = TextureLease.Lent(texture);
        using TextureLease copy = await TestHost.Renderer.Mapped(input).RunAsync(TestContext.Current.CancellationToken);
        using TextureLease reader = copy.Retain().ToSeq().Single();
        copy.Dispose();
        input.Dispose();

        _ = TexturePool.Written(texture, TextureSamples.Frame(PixelSamples.Create(extent.Width, extent.Height, Vector4.Zero), extent)).ThrowIfFail();

        Assert.Equal(source, reader.Texels<Vector4>().ToArray().Cast<Vector4>());
    }

    [Fact]
    public async Task AReleasedUploadCannotMapThePixelsStillOwnedByItsReader() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        TextureShape shape = new(extent, MTLPixelFormat.R32Uint, MTLTextureUsage.ShaderRead);
        uint[] padded = [0, 16_777_217, uint.MaxValue, 9, 41, 42, 43];
        ReadOnlySpan2D<uint> rows = new(padded, 0, extent.Height, extent.Width, 1);
        using TexturePool pool = new(host.Device);
        using TextureLease upload = pool.Leased(shape, rows, bottomUp: true).ThrowIfFail();
        using TextureLease reader = await TestHost.Renderer.Mapped(upload).RunTestAsync();

        upload.Dispose();

        _ = Assert.Throws<ObjectDisposedException>(() => upload.Texels<uint>());
        Assert.Equal<uint>([41, 42, 43, 0, 16_777_217, uint.MaxValue], reader.Texels<uint>().ToArray().Cast<uint>());
    }

    [Fact]
    public async Task TwoSimultaneousLeasesOfOneShapeHoldIndependentPixels() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] a = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y, 0.25f, 1f));
        Vector4[] b = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.Y + 1f, sample.X + 2f, 0.5f, 1f));
        using TexturePool pool = new(host.Device);
        PixelFrame first = TextureSamples.Frame(a, extent);
        PixelFrame second = TextureSamples.Frame(b, extent);
        ObjCRuntime.NativeHandle spare;
        using (TextureLease returned = pool.Leased(first).ThrowIfFail())
            spare = returned.Texture.Handle;

        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        Task<TextureLease> LeasedAsync(PixelFrame frame) => use(IO.lift(() => pool.Leased(frame))).RunAsync(scope).AsTask();
        TextureLease[] leases = await Fixtures.TogetherAsync(() => LeasedAsync(first), () => LeasedAsync(second));

        _ = Assert.Single(leases, lease => lease.Texture.Handle == spare);
        Assert.Equal(a, TextureSamples.Read(leases[0].Texture));
        Assert.Equal(b, TextureSamples.Read(leases[1].Texture));
    }

    // --- [UPLOADS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void UploadingAWholeFrameOnlyPremultipliesStraightColors(bool straight) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = [new(4f, -0.5f, 0.25f, 0.5f), new(-0.125f, 2f, 0.5f, 0f), new(0f, 0.25f, 2f, 1f),
            new(0.5f, 2f, 1f, 0.25f), new(1f, 0.5f, -1f, 0.125f), new(1f, 0f, 0.5f, 0.75f)];
        Vector4[] associated = [new(2f, -0.25f, 0.125f, 0.5f), Vector4.Zero, new(0f, 0.25f, 2f, 1f),
            new(0.125f, 0.5f, 0.25f, 0.25f), new(0.125f, 0.0625f, -0.125f, 0.125f), new(0.75f, 0f, 0.375f, 0.75f)];
        using IMTLTexture texture = host.Texture(extent, Vector4.One);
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
        using IMTLTexture texture = host.Texture(canvas, Vector4.One);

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
