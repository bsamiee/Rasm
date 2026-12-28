using System.Collections.Concurrent;
using System.Globalization;
using System.IO;
using System.Numerics;
using CoreFoundation;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Testing;
using TinyEXR;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Tests.Pipelines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PipelineAndShaderAbiTests(TestHost host) {
    private sealed class DirectProgress(Action<double> report) : IProgress<double> {
        public void Report(double value) => report(value);
    }

    [Fact]
    public void EveryKernelTheRendererNamesIsInItsCompiledLibrary() {
        using Stream stream = Assert.IsType<Stream>(typeof(MetalRenderer).Assembly.GetManifestResourceStream("Rasm.Metal.metallib"), exactMatch: false);
        using MemoryStream compiled = new();
        stream.CopyTo(compiled);
        using DispatchData data = DispatchData.FromReadOnlySpan(compiled.ToArray());
        using IMTLLibrary library = Assert.IsType<IMTLLibrary>(host.Device.CreateLibrary(data, out _), exactMatch: false);

        Assert.Empty(KernelRecord.Names.Except(library.FunctionNames, StringComparer.Ordinal));
    }

    public static TheoryData<ColorTransform, Vector4> StitchedColors { get; } = new() {
        { ColorTransform.Of([
            new ColorTransform.Affine(Matrix4x4.CreateScale(2f, 0.5f, 1f) with { Translation = new(0.125f, 0f, 0.25f) }),
            new ColorTransform.Exponent(ExponentStyle.Basic, new(2f)),
        ]), new(0.0791015625f, 0.015625f, 0.390625f, 1f) },
        { new ColorTransform.Range(Some((0f, 0.25f)), Some((0.25f, 0.75f)), Clamps: true), new(0.40625f, 0.75f, 0.75f, 1f) },
        { Transfer.Gamma.Srgb.Encode, new(0.30968254f, 0.53709873f, 0.64607662f, 1f) },
    };

    [Theory]
    [MemberData(nameof(StitchedColors), DisableDiscoveryEnumeration = true)]
    public void UploadingStitchedColorParametersPreservesTheAnalyticResult(ColorTransform transform, Vector4 expected) {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(0.078125f, 0.25f, 0.375f, 1f)], extent);

        PixelFrame rendered = TestHost.Renderer.Rendered(new Picture.Point(source, transform), extent).Run();

        Expect.Close([expected], [.. rendered.View.Span], 1e-5f);
    }

    public static TheoryData<LutInterpolation, Vector4, Vector4> CrossChannelCubes { get; } = new() {
        { LutInterpolation.Trilinear, new(0.1875f, 0.09375f, 0.125f, 1f), new(0.09375f, 0.125f, 0.1875f, 1f) },
        { LutInterpolation.Tetrahedral, new(0.375f, 0.25f, 0.25f, 1f), new(0.25f, 0.25f, 0.375f, 1f) },
    };

    [Theory]
    [MemberData(nameof(CrossChannelCubes), DisableDiscoveryEnumeration = true)]
    public void CubeInterpolationRespectsItsDomainAndTheSelectedCrossChannelWeights(LutInterpolation interpolation, Vector4 first, Vector4 second) {
        float[] corners = [
            0f, 0f, 0f, 0f, 0f, 0f,
            0f, 0f, 0f, 1f, 0f, 0f,
            0f, 0f, 0f, 0f, 0f, 1f,
            0f, 1f, 0f, 1f, 1f, 1f,
        ];
        ColorTransform cube = ColorTransform.Cube.From(2, corners, new(-2f, 0f, 4f), new(2f, 8f, 6f), interpolation).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Picture source = TextureSamples.Pass([new(0f, 3f, 4.5f, 1f), new(-0.5f, 2f, 5f, 1f)], extent);

        PixelFrame rendered = TestHost.Renderer.Rendered(new Picture.Point(source, cube), extent).Run();

        Expect.Close([first, second], [.. rendered.View.Span], 1e-5f);
    }

    [Theory]
    [InlineData(100d)]
    [InlineData(1000d)]
    [InlineData(10_000d)]
    public void AcesKeepsANeutralExposureRampNeutralAndIncreasing(double peakNits) {
        PixelExtent extent = PixelExtent.Validated(8, 1).ThrowIfFail();
        float[] exposures = [0f, 0.01f, 0.05f, 0.18f, 0.5f, 1.5f, 4f, 16f];
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(new Vector3(exposures[sample.X]), 1f));
        ColorEncoding target = new(Gamut.Rec2020, new Transfer.Linear());
        DisplayDevice device = new(target, Luminance.FromNits(peakNits), target.Gamut);
        ColorTransform forward = new ToneMapping.AcesOutput().Transform(Gamut.Acescg, device).ThrowIfFail().Formed(new ColorEncoding(Gamut.Acescg, new Transfer.Linear()), target);

        PixelFrame rendered = TestHost.Renderer.Rendered(new Picture.Point(TextureSamples.Pass(source, extent), forward), extent).Run();
        Vector4[] pixels = [.. rendered.View.Span];

        Assert.Equal(0f, pixels[0].X, 1e-4f);
        Assert.All(pixels, static pixel => Expect.Close([new Vector4(new Vector3(pixel.X), 1f)], [pixel], 2e-3f));
        Assert.All(pixels.Zip(pixels.Skip(1)), static pair => Assert.True(
            pair.Second.X > pair.First.X, string.Create(CultureInfo.InvariantCulture, $"Exposure ramp fell from {pair.First.X} to {pair.Second.X}.")));
    }

    [Fact]
    public void DeepNoncommutingDistanceFieldsReportStackOverflowAsARefusal() {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        DistanceField leaf = DistanceField.Shape.Box(new(0.25f, 0.25f));
        DistanceField field = Enumerable.Range(0, 80).Aggregate(leaf, (current, _) => new DistanceField.Joined(leaf, current, ShapeOperation.Difference, 0.01f));
        Picture pass = new Picture.Generated(extent, new ProceduralField.Distance(field, Matrix3x2.Identity));

        Expect.FailedReason(TestHost.Renderer.Rendered(pass, extent).RunSafe(), MetalReason.Overflow);
    }

    [Fact(Timeout = 15000)]
    public async Task ProgressReportsIntermediateWorkAndReachesOneWithoutGoingBackwards() {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y, 0.5f, 1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[source.Length]);
        Picture pass = new Picture.Filtered(new Picture.Frame().Exposed(1f), new ImageFilter.Gaussian(2d, WrapMode.Clamp));
        ConcurrentQueue<double> reported = new();
        TaskCompletionSource terminal = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IProgress<double> progress = new DirectProgress(value => {
            reported.Enqueue(value);
            _ = value >= 1d && terminal.TrySetResult();
        });

        CancellationToken token = TestContext.Current.CancellationToken;
        using Submission submission = await TestHost.Renderer.Submit(pass, new FrameTextures(input, output, []), progress: Some(progress)).RunAsync(token);
        _ = await submission.Completed.RunAsync(token);
        await terminal.Task.WaitAsync(token);
        double[] readings = [.. reported];

        Assert.InRange(readings[0], double.Epsilon, double.BitDecrement(1d));
        Assert.Equal(1d, readings[^1]);
        Assert.All(readings.Zip(readings.Skip(1)), static pair => Assert.True(
            pair.Second > pair.First, string.Create(CultureInfo.InvariantCulture, $"Progress moved from {pair.First} to {pair.Second}.")));
    }

    [Fact(Timeout = 15000)]
    public async Task ConcurrentDispatchesOfOneProgramKeepTheirOwnColorCoefficients() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(7, 3).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static _ => new Vector4(0.25f, 0.5f, 0.75f, 1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);

        Vector4[][] results = await Fixtures.TogetherAsync(
            () => DispatchAsync(new Vector3(2f, 0.5f, 1f)),
            () => DispatchAsync(new Vector3(1f, 1.5f, 0.5f)));

        Expect.Close(PixelSamples.Create(extent.Width, extent.Height, static _ => new Vector4(0.25f, 0.0625f, 0.5625f, 1f)), results[0], 1e-5f);
        Expect.Close(PixelSamples.Create(extent.Width, extent.Height, static _ => new Vector4(0.0625f, 0.5625f, 0.140625f, 1f)), results[1], 1e-5f);

        async Task<Vector4[]> DispatchAsync(Vector3 coefficients) {
            using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[source.Length]);
            ColorTransform transform = ColorTransform.Of([
                new ColorTransform.Affine(Matrix4x4.CreateScale(coefficients)),
                new ColorTransform.Exponent(ExponentStyle.Basic, new(2f)),
            ]);
            Picture pass = new Picture.Point(new Picture.Frame(), transform);
            _ = await TestHost.Drawn(pass, new FrameTextures(input, output, [])).RunAsync(cancellation);
            return TextureSamples.Read(output);
        }
    }
}
