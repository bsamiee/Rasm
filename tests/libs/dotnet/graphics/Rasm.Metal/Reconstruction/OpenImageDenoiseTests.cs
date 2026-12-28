using System.Numerics;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Reconstruction;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OpenImageDenoiseTests(DenoisingHost host) : IClassFixture<DenoisingHost> {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(61, 37).ThrowIfFail();

    private static readonly Vector4[] s_albedo = PixelSamples.Create(s_extent.Width, s_extent.Height, static sample =>
        sample.X < s_extent.Width / 2 ? new(0.25f, 0.625f, 0.875f, 1f) : new(0.875f, 0.25f, 0.375f, 1f));

    private static readonly Vector4[] s_normals = PixelSamples.Create(s_extent.Width, s_extent.Height, static sample =>
        sample.X < s_extent.Width / 2 ? new(0f, 0f, 1f, 1f) : new(0.6f, 0f, 0.8f, 1f));

    public static TheoryData<DenoiseFilter<Picture>, float> Filters { get; } = new() {
        {
            new DenoiseFilter<Picture>(DenoiseKind.Beauty, DenoiseQuality.High) {
                Guides = Some((TextureSamples.Pass(s_albedo, s_extent), Some(TextureSamples.Pass(s_normals, s_extent)))), Prefilter = GuidePrefilter.None,
            }, 0.01f
        },
        { new DenoiseFilter<Picture>(DenoiseKind.Beauty, DenoiseQuality.Fast), 0.02f },
        { new DenoiseFilter<Picture>(DenoiseKind.Beauty, DenoiseQuality.Balanced), 0.02f },
        { new DenoiseFilter<Picture>(DenoiseKind.Lightmap, DenoiseQuality.Fast), 0.02f },
        { new DenoiseFilter<Picture>(DenoiseKind.DirectionalLightmap, DenoiseQuality.Fast), 0.02f },
        { new DenoiseFilter<Picture>(DenoiseKind.Albedo, DenoiseQuality.Fast), 0.02f },
        { new DenoiseFilter<Picture>(DenoiseKind.Normal, DenoiseQuality.Fast), 0.02f },
    };

    [Theory]
    [MemberData(nameof(Filters), DisableDiscoveryEnumeration = true)]
    public async Task APictureIsCleanedAsTheStockReleaseCleansIt(DenoiseFilter<Picture> filter, float tolerance) {
        Vector4[] samples = PixelSamples.Create(s_extent.Width, s_extent.Height, sample => {
            float noise = ((sample.X * 13 + sample.Y * 7) % 17 - 8) * 0.125f;
            bool left = sample.X < s_extent.Width / 2;
            float angle = (left ? -0.58f : 0.7f) + 0.4f * noise;
            return filter.Kind switch {
                DenoiseKind.Beauty or DenoiseKind.Lightmap => new Vector4((left ? new(1.375f, 2.75f, 4.125f) : new Vector3(7.5f, 2.25f, 1.5f)) + noise * new Vector3(1f, -0.5f, 0.75f), 1f),
                DenoiseKind.Albedo => new Vector4(0.5f + 0.4f * noise, 0.25f - 0.2f * noise, 0.35f + 0.1f * noise, 1f),
                DenoiseKind.Normal or DenoiseKind.DirectionalLightmap => new Vector4(float.Sin(angle), 0f, float.Cos(angle), 1f),
            };
        });
        using IMTLCommandQueue? queue = host.Renderer.Device.CreateCommandQueue();
        Assert.NotNull(queue);
        (Vector4[] albedo, Vector4[] normals) = filter.Guides.IsSome ? (s_albedo, s_normals) : ([], []);

        Vector3[] expected = StockOidn.Render(queue, s_extent, samples, albedo, normals, filter);
        PixelFrame actual = await host.Renderer.Rendered(new Picture.Denoised(TextureSamples.Pass(samples, s_extent), filter), s_extent).RunAsync(TestContext.Current.CancellationToken);

        Vector4[] texels = [.. actual.View.Span];
        Expect.Close(expected, [.. texels.Select(Vector.AsVector3)], tolerance, ImageError);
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
        using TextureLease input = host.Renderer.Textures.Leased(shape, new ReadOnlySpan2D<Vector4>(samples, extent.Height, extent.Width)).ThrowIfFail();
        using IMTLTexture output = TextureSamples.Allocate(host.Renderer.Device, extent, shape.Format, MTLTextureUsage.ShaderWrite);
        Picture pass = new Picture.Denoised(new Picture.Frame(), new DenoiseFilter<Picture>(DenoiseKind.Beauty, DenoiseQuality.Fast));
        FrameTextures frame = new(input.Texture, output, []);
        using Submission submission = await host.Renderer.Submit(pass, frame).RunAsync(token);
        _ = await submission.Completed.RunAsync(token);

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
            new DenoiseFilter<Picture>(DenoiseKind.Beauty, DenoiseQuality.Fast));
        Picture second = new Picture.Denoised(TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, _ => shaded), extent),
            new DenoiseFilter<Picture>(DenoiseKind.Beauty, DenoiseQuality.Fast));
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
        DenoiseFilter<Picture> filter = new(DenoiseKind.Beauty, DenoiseQuality.Fast) { Guides = Some((albedo, Some(normal))) };

        Fault<MetalReason> refused = await Expect.FailReasonAsync(host.Renderer.Rendered(new Picture.Denoised(color, filter), extent), MetalReason.Invalid);

        Assert.Contains(wrongAlbedo ? "albedo" : "normal", $"{refused.Subject}", StringComparison.Ordinal);
    }

    private static double ImageError(Vector3[] expected, Vector3[] actual)
        => expected.Length == actual.Length
            ? expected.Zip(actual, static (reference, pixel) => {
                Vector3 error = Vector3.Abs(pixel - reference) / Vector3.Max(Vector3.One, Vector3.Abs(reference));
                return float.Max(error.X, float.Max(error.Y, error.Z));
            }).Max()
            : double.PositiveInfinity;
}
