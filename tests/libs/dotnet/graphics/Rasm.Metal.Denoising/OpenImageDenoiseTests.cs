using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Denoising.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OpenImageDenoiseTests(TestHost host) {
    [Fact]
    public async Task CleanAlbedoAndNormalsSteerHdrDenoisingWithoutClippingLight() {
        PixelExtent extent = PixelExtent.Validated(61, 37).ThrowIfFail();
        Vector4[] color = PixelSamples.Create(extent.Width, extent.Height, sample => {
            float noise = ((sample.X * 13 + sample.Y * 7) % 17 - 8) * 0.125f;
            Vector3 light = sample.X < extent.Width / 2 ? new(1.375f, 2.75f, 4.125f) : new(7.5f, 2.25f, 1.5f);
            return new Vector4(light + noise * new Vector3(1f, -0.5f, 0.75f), 1f);
        });
        Vector4[] albedo = PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.X < extent.Width / 2 ? new(0.25f, 0.625f, 0.875f, 1f) : new(0.875f, 0.25f, 0.375f, 1f));
        Vector4[] normals = PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.X < extent.Width / 2 ? new(0f, 0f, 1f, 1f) : new(0.6f, 0f, 0.8f, 1f));
        DenoiseGuides<Picture> guides = new(TextureSamples.Pass(albedo, extent), Some(TextureSamples.Pass(normals, extent)), Clean: true);
        DenoiseFilter<Picture>.Beauty beauty = new(Some(guides));
        const DenoiseQuality Quality = DenoiseQuality.High;
        using IMTLCommandQueue? queue = host.Renderer.Device.CreateCommandQueue();
        Assert.NotNull(queue);

        Vector3[] expected = StockOidn.Render(queue, extent, color, albedo, normals, beauty, Quality);
        PixelFrame actual = await host.Renderer.Rendered(new Picture.Denoised(TextureSamples.Pass(color, extent), beauty, Quality), extent)
            .RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(extent, actual.Extent);
        Vector4[] texels = [.. actual.View.Span];
        Expect.Close(expected, [.. texels.Select(Vector.AsVector3)], 0.01f, ImageError);
    }

    public static TheoryData<DenoiseFilter<Picture>, DenoiseQuality> FilterModes { get; } = new() {
        { new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Fast },
        { new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Balanced },
        { new DenoiseFilter<Picture>.Lightmap(Directional: false), DenoiseQuality.Fast },
        { new DenoiseFilter<Picture>.Lightmap(Directional: true), DenoiseQuality.Fast },
        { new DenoiseFilter<Picture>.Albedo(), DenoiseQuality.Fast },
        { new DenoiseFilter<Picture>.Normal(), DenoiseQuality.Fast },
    };

    [Theory]
    [MemberData(nameof(FilterModes), DisableDiscoveryEnumeration = true)]
    public async Task AFilterUsesTheRequestedNativeModeAndQuality(DenoiseFilter<Picture> filter, DenoiseQuality quality) {
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, sample => {
            float noise = ((sample.X * 7 + sample.Y * 11) % 13 - 6) * 0.065f;
            float angle = (sample.X < extent.Width / 2 ? -0.58f : 0.7f) + noise;
            return filter is DenoiseFilter<Picture>.Normal or DenoiseFilter<Picture>.Lightmap { Directional: true }
                ? new Vector4(float.Sin(angle), 0f, float.Cos(angle), 1f)
                : new Vector4(0.5f + noise, 0.25f - noise / 2f, 0.35f + noise / 3f, 1f);
        });
        using IMTLCommandQueue? queue = host.Renderer.Device.CreateCommandQueue();
        Assert.NotNull(queue);

        Vector3[] expected = StockOidn.Render(queue, extent, samples, [], [], filter, quality);
        PixelFrame actual = await host.Renderer.Rendered(new Picture.Denoised(TextureSamples.Pass(samples, extent).Opaque, filter, quality), extent)
            .RunAsync(TestContext.Current.CancellationToken);

        Vector4[] texels = [.. actual.View.Span];
        Expect.Close(expected, [.. texels.Select(Vector.AsVector3)], 0.02f, ImageError);
    }

    [Fact]
    public async Task DenoisingKeepsCoverageAtEveryPixel() {
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, static sample => {
            float alpha = (sample.X + 2 * sample.Y) % 9 / 8f;
            return new Vector4(new Vector3(0.4f, 0.7f, 0.2f) * alpha, alpha);
        });
        CancellationToken token = TestContext.Current.CancellationToken;
        TextureShape shape = new(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        ReadOnlySpan<byte> storage = MemoryMarshal.AsBytes(samples.AsSpan());
        using TextureLease input = host.Renderer.Textures.Leased(shape, storage, storage.Length / extent.Height).ThrowIfFail();
        using IMTLTexture output = TextureSamples.Allocate(host.Renderer.Device, extent, shape.Format, MTLTextureUsage.ShaderWrite);
        Picture pass = new Picture.Denoised(new Picture.Frame(), new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Fast);
        FrameTextures frame = new(input.Texture, output, []);
        using MPSCommandBuffer buffer = await host.Renderer.Encode(pass, frame).RunAsync(token);
        await MetalRenderer.Completed(buffer).RunAsync(token);

        Vector4[] texels = TextureSamples.Read(output);
        Assert.Equal(samples.Select(static pixel => pixel.W), texels.Select(static pixel => pixel.W));
        Assert.Equal(samples, TextureSamples.Read(input.Texture));
    }

    [Fact]
    public async Task TwoDenoiseRequestsKeepTheirOwnLightAndCoverage() {
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        Vector4 lit = new(2f, 0.5f, 0.25f, 1f);
        Vector4 shaded = new(0.125f, 1.5f, 0.25f, 0.5f);
        Picture first = new Picture.Denoised(TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => lit), extent),
            new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Fast);
        Picture second = new Picture.Denoised(TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => shaded), extent),
            new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Fast);
        CancellationToken token = TestContext.Current.CancellationToken;

        PixelFrame[] frames = await Fixtures.TogetherAsync(
            () => host.Renderer.Rendered(first, extent).RunAsync(token).AsTask(),
            () => host.Renderer.Rendered(second, extent).RunAsync(token).AsTask());

        Expect.Close(lit, frames[0].View.Span[extent.Height / 2, extent.Width / 2], 0.15f);
        Expect.Close(shaded, frames[1].View.Span[extent.Height / 2, extent.Width / 2], 0.15f);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task EachGuideMustMatchBothDimensionsOfTheBeautyPass(bool wrongAlbedo) {
        PixelExtent extent = PixelExtent.Validated(48, 32).ThrowIfFail();
        PixelExtent transposed = extent.Transposed;
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, static _ => new(0.125f, 0.25f, 0.5f, 1f));
        Picture color = TextureSamples.Pass(samples, extent);
        Picture albedo = TextureSamples.Pass(samples, wrongAlbedo ? transposed : extent);
        Picture normal = TextureSamples.Pass(samples, wrongAlbedo ? extent : transposed);
        DenoiseFilter<Picture>.Beauty filter = new(Some(new DenoiseGuides<Picture>(albedo, Some(normal), Clean: true)));

        await Expect.FailReasonAsync(host.Renderer.Rendered(new Picture.Denoised(color, filter, DenoiseQuality.Fast), extent), MetalReason.Mismatch);
    }

    [Fact]
    public void RewritingATextureDenoisesItsNewPixelsWithoutAContentHint() {
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4[] first = PixelSamples.Create(extent.Width, extent.Height, new Vector4(0.5f, 0.375f, 0.25f, 1f));
        PixelFrame replacement = new(default, extent, extent, colors,
            PixelSamples.Fill(extent.Width, extent.Height, new Vector4(0.125f, 0.75f, 0.5f, 1f)));
        Picture pass = new Picture.Denoised(new Picture.Frame(), new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Fast);
        Picture reference = new Picture.Denoised(Picture.Of(replacement), new DenoiseFilter<Picture>.Beauty(None), DenoiseQuality.Fast);
        Vector4[] detached = [.. host.Renderer.Rendered(reference, extent).Run().View.Span];
        using IMTLTexture input = TextureSamples.Texture(host.Renderer.Device, extent, first);
        using IMTLTexture output = TextureSamples.Texture(host.Renderer.Device, extent, new Vector4[first.Length]);
        FrameTextures supplied = new(input, output, []);
        using MPSCommandBuffer before = host.Renderer.Encode(pass, supplied).Run();
        before.Commit();
        before.WaitUntilCompleted();
        int center = extent.Height / 2 * extent.Width + extent.Width / 2;
        Assert.True(Vector3.Distance(TextureSamples.Read(output)[center].AsVector3(), detached[center].AsVector3()) > 0.125f);

        _ = TexturePool.Written(input, replacement).ThrowIfFail();
        using MPSCommandBuffer after = host.Renderer.Encode(pass, supplied).Run();
        after.Commit();
        after.WaitUntilCompleted();

        Expect.Close(detached, TextureSamples.Read(output), 1e-4f);
    }

    private static double ImageError(Vector3[] expected, Vector3[] actual)
        => expected.Length == actual.Length
            ? expected.Zip(actual, static (reference, pixel) => {
                Vector3 error = Vector3.Abs(pixel - reference) / Vector3.Max(Vector3.One, Vector3.Abs(reference));
                return float.Max(error.X, float.Max(error.Y, error.Z));
            }).Max()
            : double.PositiveInfinity;
}
