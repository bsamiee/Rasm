using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

[CollectionDefinition(DisableParallelization = true)]
public sealed class ExclusiveRenderer;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MetalRendererTests(TestHost host) {
    private static Vector4[] Samples(PixelExtent extent, float scale)
        => PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(scale * (1 << (sample.Index % 5)), sample.X * 0.25f, sample.Y * 0.5f, 0.25f));

    // --- [WRITES]

    [Fact]
    public void DispatchWritesEveryTexelOfANonSquareCallerTarget() {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(sample.X * 0.25f, sample.Y * 0.5f, -0.125f, 0.5f));
        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(sample.X * 0.5f, sample.Y, -0.25f, 0.5f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, new Vector4(-11f)));

        using MPSCommandBuffer command = MetalRenderer.For(host.Device).Run().Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();
        command.Commit();
        command.WaitUntilCompleted();

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(expected, TextureSamples.Read(output));
    }

    [Theory]
    [InlineData(MTLTextureUsage.ShaderWrite)]
    [InlineData(MTLTextureUsage.RenderTarget)]
    public async Task WritingBgra8ConvertsOnlyTheRequestedRegionAndPreservesAlpha(MTLTextureUsage usage) {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Rectangle region = new(1, 0, 2, 2);
        Vector4 untouched = new(0.125f, 0.25f, 0f, 0.5f);
        Vector4[] source = [untouched, new(0.125f, 0.25f, 0f, 0.5f), new(0.75f, -0.5f, 0.375f, 1f),
            untouched, new(0.25f, 0.375f, 0.125f, 0.75f), new(0.625f, 0.125f, -0.25f, 0.5f)];
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Allocate(host.Device, extent, MTLPixelFormat.BGRA8Unorm, usage);
        MetalRenderer renderer = await MetalRenderer.For(host.Device).RunAsync(token);
        FrameTextures frame = new(input, output, []) { Region = Some(region) };
        using (MPSCommandBuffer seeded = await renderer.Encode(new Picture.Frame(), frame with { Region = None }).RunAsync(token))
            _ = await MetalRenderer.Completed(seeded).RunAsync(token);
        using MPSCommandBuffer command = await renderer.Encode(new Picture.Frame().Exposed(1f), frame).RunAsync(token);

        _ = await MetalRenderer.Completed(command).RunAsync(token);

        Assert.Equal<byte>([0, 64, 32, 128, 0, 128, 64, 128, 191, 0, 255, 255, 0, 64, 32, 128, 64, 191, 128, 191, 0, 64, 255, 128],
            TextureSamples.ReadBgra8(output));
    }

    [Theory]
    [InlineData(MTLTextureUsage.ShaderWrite)]
    [InlineData(MTLTextureUsage.RenderTarget)]
    public void WritingHalfFloatPreservesHighlightsAndNegativeChannels(MTLTextureUsage usage) {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, [
            new(0.75f, -0.125f, 0.03125f, 0.5f), new(2f, 0.125f, -0.5f, 0.25f),
            new(-2f, 1f, 0.375f, 1f), new(0f, -0.25f, 4f, 0.125f),
        ]);
        using IMTLTexture output = TextureSamples.Allocate(host.Device, extent, MTLPixelFormat.RGBA16Float, usage);
        using MPSCommandBuffer command = MetalRenderer.For(host.Device).Run().Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();

        command.Commit();
        command.WaitUntilCompleted();

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal([
            (Half)1.5f, (Half)(-0.25f), (Half)0.0625f, (Half)0.5f, (Half)4f, (Half)0.25f, (Half)(-1f), (Half)0.25f,
            (Half)(-4f), (Half)2f, (Half)0.75f, (Half)1f, (Half)0f, (Half)(-0.5f), (Half)8f, (Half)0.125f,
        ], TextureSamples.ReadRgba16(output));
    }

    // --- [SUBMISSIONS]

    [Fact(Timeout = 15000)]
    public async Task CancellingAWaitAllowsAnotherWaitOnTheSameSubmission() {
        CancellationToken test = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, [new(0.5f, 0.25f, 0.125f, 1f)]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, [Vector4.Zero]);
        using IMTLSharedEvent? gate = host.Device.CreateSharedEvent();
        Assert.NotNull(gate);
        MetalRenderer renderer = await MetalRenderer.For(host.Device).RunAsync(test);
        using MPSCommandBuffer command = await renderer.Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunAsync(test);
        IMTLCommandBuffer root = command.RootCommandBuffer;
        root.EncodeWait(gate, 1);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(test);
        try {
            await Assert.ThrowsAnyAsync<OperationCanceledException>(async () => {
                ValueTask<Unit> pending = MetalRenderer.Completed(command).RunAsync(stop.Token);
                Assert.True(root.Status is MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled);
                await stop.CancelAsync();
                await pending;
            });
            Assert.True(root.Status is MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled);
            Assert.Equal(Vector4.Zero, Assert.Single(TextureSamples.Read(output)));
        } finally {
            gate.SignaledValue = 1;
            await MetalRenderer.Completed(command).RunAsync(test);
        }

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(new Vector4(1f, 0.5f, 0.25f, 1f), Assert.Single(TextureSamples.Read(output)));
    }

    [Fact]
    public void ReplacingOnlyTheGuideInvalidatesARetainedPrefix() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4 original = new(0.25f, 0.5f, 0f, 1f);
        Vector4 firstGuide = new(1f, 0f, 0.25f, 1f);
        Vector4 nextGuide = new(0f, 0.25f, 1f, 1f);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, [original]);
        using IMTLTexture guide = TextureSamples.Texture(host.Device, extent, [firstGuide]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, [Vector4.Zero]);
        UInt128 guideDigest = TexturePool.Digest(PixelFrame.Row([firstGuide], colors).ThrowIfFail());
        FrameTextures textures = new(input, output, new Dictionary<GuideRole, IMTLTexture> { [GuideRole.Albedo] = guide }.ToFrozenDictionary()) {
            Content = Some(TexturePool.Digest(PixelFrame.Row([original], colors).ThrowIfFail())),
            GuideContents = new Dictionary<GuideRole, UInt128> { [GuideRole.Albedo] = guideDigest }.ToFrozenDictionary(),
        };
        Picture blend = BlendingMode.Normal.Composite(new Picture.Frame(), new Picture.Guide(GuideRole.Albedo), 0.5f, []);
        Picture pass = new Picture.Retained(blend).Exposed(2f);
        MetalRenderer renderer = MetalRenderer.For(host.Device).Run();
        using MPSCommandBuffer initial = renderer.Encode(pass, textures).Run();
        initial.Commit();
        initial.WaitUntilCompleted();
        Assert.Equal(new Vector4(2.5f, 1f, 0.5f, 1f), Assert.Single(TextureSamples.Read(output)));

        PixelFrame replacement = PixelFrame.Row([nextGuide], colors).ThrowIfFail();
        _ = TexturePool.Written(guide, replacement).ThrowIfFail();
        using MPSCommandBuffer changed = renderer.Encode(pass, textures with {
            GuideContents = new Dictionary<GuideRole, UInt128> { [GuideRole.Albedo] = TexturePool.Digest(replacement) }.ToFrozenDictionary(),
        }).Run();
        changed.Commit();
        changed.WaitUntilCompleted();

        Assert.Equal(new Vector4(0.5f, 1.5f, 2f, 1f), Assert.Single(TextureSamples.Read(output)));
    }

    [Fact]
    public async Task IdenticalMetersBeforeAndAfterExposureReadTheirOwnPasses() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => sample.X is 0
            ? new Vector4(0.0625f, 0.0625f, 0.0625f, 1f)
            : new Vector4(0.25f, 0.25f, 0.25f, 1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[source.Length]);
        Measurement meter = new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb);
        Picture.Frame frame = new();
        Picture exposed = frame.Exposed(2f);
        Picture.Measured before = new(frame, meter);
        Picture.Measured after = new(exposed, meter);
        MetalRenderer renderer = await MetalRenderer.For(host.Device).RunAsync(token);
        using MPSCommandBuffer command = await renderer.Encode(exposed.Exposed(-1f), new FrameTextures(input, output, []), readings: [before, after]).RunAsync(token);

        _ = await MetalRenderer.Completed(command).RunAsync(token);
        HashMap<Picture.Measured, MeasuredValue> readings = MetalRenderer.Measured(command).ThrowIfFail();

        Assert.Equal(0.1875f, Assert.IsType<MeasuredValue.Statistic>(readings[before]).Value.X, 1e-5f);
        Assert.Equal(0.75f, Assert.IsType<MeasuredValue.Statistic>(readings[after]).Value.X, 1e-5f);
    }

    [Fact]
    public void ASecondReadbackCannotOverwriteTheFirstFramesStorage() {
        PixelExtent extent = PixelExtent.Validated(13, 5).ThrowIfFail();
        Vector4[] original = Samples(extent, 2f);
        Vector4[] changed = Samples(extent, 3f);

        PixelFrame first = TestHost.Renderer.Rendered(TextureSamples.Pass(original, extent), extent).Run();
        _ = TestHost.Renderer.Rendered(TextureSamples.Pass(changed, extent), extent).Run();

        Vector4[] kept = [.. first.View.Span];
        Assert.Equal(original, kept);
    }

    // --- [UNWRITTEN_TARGETS]

    public static TheoryData<ImageFilter> AbandonedFilters { get; } = [
        new ImageFilter.Gaussian(8d, WrapMode.Clamp),
        new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false),
    ];

    [Theory]
    [MemberData(nameof(AbandonedFilters), DisableDiscoveryEnumeration = true)]
    public void DisposingAnUncommittedFilterLeavesTheCallerTargetUntouched(ImageFilter filter) {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        Vector4[] sentinel = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(-sample.X, -sample.Y, -1f, -1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, sentinel);
        Picture pass = new Picture.Filtered(new Picture.Frame(), filter);

        MetalRenderer.For(host.Device).Run().Encode(pass, new FrameTextures(input, output, [])).Run().Dispose();

        Assert.Equal(sentinel, TextureSamples.Read(output));
    }

    [Theory]
    [InlineData(MTLTextureUsage.ShaderWrite)]
    [InlineData(MTLTextureUsage.RenderTarget)]
    public void CuttingWorkIntoTheShortestCommandsKeepsEveryPixel(MTLTextureUsage usage) {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Picture pass = new Picture.Point(new Picture.Filtered(new Picture.Frame().Exposed(1f), new ImageFilter.Gaussian(1.5d, WrapMode.Clamp)),
            new ColorTransform.Exponent(ExponentStyle.BasicFwd, new(1.25f), Vector3.Zero));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, Samples(extent, 1f));
        MetalRenderer renderer = MetalRenderer.For(host.Device).Run();

        Assert.Equal(Paced(GpuPace.Frame), Paced(GpuPace.Validated(NodaTime.Duration.FromNanoseconds(1), 1d).ThrowIfFail()));

        Vector4[] Paced(GpuPace pace) {
            using IMTLTexture output = TextureSamples.Allocate(host.Device, extent, MTLPixelFormat.RGBA32Float, usage);
            using MPSCommandBuffer command = renderer.Encode(pass, new FrameTextures(input, output, []) { Pace = pace }).Run();
            command.Commit();
            command.WaitUntilCompleted();
            return TextureSamples.Read(output);
        }
    }

    [Fact]
    public void DisposingAnUncommittedColorChainLeavesTheCallerTargetUntouched() {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] sentinel = Samples(extent, -1f);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, Samples(extent, 1f));
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, sentinel);

        MetalRenderer.For(host.Device).Run().Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run().Dispose();

        Assert.Equal(sentinel, TextureSamples.Read(output));
    }

    [Fact]
    public void RefusingAnOversizeFilterLeavesTheTargetUntouchedAndUsableForARetry() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        Vector4[] sentinel = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(-sample.X, -sample.Y, -1f, -1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, sentinel);
        Picture intermediate = new Picture.Filtered(new Picture.Frame(), new ImageFilter.Gaussian(1.5d, WrapMode.Clamp));
        PixelExtent oversized = PixelExtent.Validated(TexturePool.MaximumExtent + 1, extent.Height).ThrowIfFail();
        Picture expanded = new Picture.Filtered(intermediate, new ImageFilter.Scale(oversized, Sampling.Linear));
        Picture broken = new Picture.Filtered(expanded, new ImageFilter.Crop(new(0, 0, extent.Width, extent.Height)));

        MetalRenderer renderer = MetalRenderer.For(host.Device).Run();
        FrameTextures textures = new(input, output, []);

        Expect.FailedReason(renderer.Encode(broken, textures).RunSafe(), MetalReason.Oversize);
        Assert.Equal(sentinel, TextureSamples.Read(output));
        using MPSCommandBuffer retry = renderer.Encode(new Picture.Frame().Exposed(1f), textures).Run();
        retry.Commit();
        retry.WaitUntilCompleted();

        Assert.Equal(source.Select(static pixel => new Vector4(2f * pixel.AsVector3(), pixel.W)), TextureSamples.Read(output));
    }

    [Fact]
    public void RefusingAMismatchedTargetPreservesTheCallerPixels() {
        PixelExtent inputSize = PixelExtent.Validated(4, 3).ThrowIfFail();
        PixelExtent outputSize = PixelExtent.Validated(3, 4).ThrowIfFail();
        Vector4[] source = Samples(inputSize, 1f);
        Vector4[] sentinel = Samples(outputSize, -1f);
        using IMTLTexture input = TextureSamples.Texture(host.Device, inputSize, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, outputSize, sentinel);

        Expect.FailedReason(MetalRenderer.For(host.Device).Run().Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunSafe(), MetalReason.Mismatch);

        Assert.Equal(sentinel, TextureSamples.Read(output));
    }

    // --- [EFFECTS]

    [Fact]
    public async Task APictureFormedForADisplayComesBackEncodedForItAndAnExposedOneStaysAsItWas() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelContent.Colors light = new(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb));
        PixelFrame scene = PixelFrame.Row([new(0.25f, 0.25f, 0.25f, 1f)], light).ThrowIfFail();

        PixelFrame formed = await scene.With(new ImageFormation(new ToneMapping.PbrNeutral())).RunAsync(token);
        PixelFrame exposed = await scene.With(new SceneExposure(1f)).RunAsync(token);

        Assert.Equal(Some(ColorEncoding.Srgb), formed.Content.Encoding);
        Assert.Equal(light.Encoding, exposed.Content.Encoding);
        Expect.Close(new Vector4(0.4956f, 0.4956f, 0.4956f, 1f), formed.View.Span[0, 0], 2e-3);
        Expect.Close(new Vector4(0.5f, 0.5f, 0.5f, 1f), exposed.View.Span[0, 0], 1e-3);
    }

    // --- [BAKING]

    [Theory]
    [InlineData(646)]
    [InlineData(int.MaxValue)]
    public void BakingRefusesACubeWhoseNodesCannotFitInASingleTexture(int size) {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());

        Expect.FailedReason(MetalRenderer.Bake(LutSpace.Of(linear), size, static pass => pass, linear.Gamut, linear).RunSafe(), MetalReason.Oversize);
    }

    [Fact]
    public void BakingRefusesALatticeWithOnlyOneNodePerChannel() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());

        Expect.FailedReason(MetalRenderer.Bake(LutSpace.Of(linear), 1, static pass => pass, linear.Gamut, linear).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void BakingAFoldedLatticePreservesItsInteriorSamplesAcrossTextureRows() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        Matrix4x4 grade = Matrix4x4.CreateScale(0.5f, 0.25f, 0.75f) with { Translation = new(0.125f, 0f, -0.0625f) };
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] samples = [new(0.375f, 0.625f, 0.125f, 1f), new(0.875f, 0.125f, 0.625f, 1f)];

        ColorTransform baked = MetalRenderer.Bake(LutSpace.Of(linear), 33, pass => new Picture.Point(pass, new ColorTransform.Affine(grade)), linear.Gamut, linear).Run();
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Point(TextureSamples.Pass(samples, extent), baked), extent).Run();

        Expect.Close([new Vector4(0.3125f, 0.15625f, 0.03125f, 1f), new Vector4(0.5625f, 0.03125f, 0.40625f, 1f)], result.View.Span.GetRowSpan(0), 1e-5f);
    }

    [Fact]
    public void BakingWithAShaperPreservesOverRangeLinearLightWhenEvaluated() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorTransform shaper = new ColorTransform.Affine(Matrix4x4.CreateScale(0.25f));
        ColorTransform unshaper = new ColorTransform.Affine(Matrix4x4.CreateScale(4f));
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] source = [new(0.125f, 3f, 1.5f, 1f), new(2.5f, 0.25f, 3.5f, 1f)];

        ColorTransform baked = MetalRenderer.Bake(new LutSpace(linear, shaper, unshaper), 5, static pass => pass.Exposed(-1f), linear.Gamut, linear).Run();
        PixelFrame result = TestHost.Renderer.Rendered(new Picture.Point(TextureSamples.Pass(source, extent), baked), extent).Run();

        Expect.Close([new Vector4(0.0625f, 1.5f, 0.75f, 1f), new Vector4(1.25f, 0.125f, 1.75f, 1f)], result.View.Span.GetRowSpan(0), 1e-5f);
    }
}

[Collection<ExclusiveRenderer>]
public sealed class RendererQueueTests(TestHost host) {
    [Fact(Timeout = 15000)]
    public async Task RetiringTheRendererKeepsAnUnfinishedCommandsResourcesAlive() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(7, 3).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y * 0.5f, 0.75f, 1f));
        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X * 2f, sample.Y, 1.5f, 1f));
        using MetalRenderer renderer = await MetalRenderer.For(host.Device).RunAsync(token);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[source.Length]);
        using IMTLSharedEvent? gate = host.Device.CreateSharedEvent();
        Assert.NotNull(gate);
        using MPSCommandBuffer command = await renderer.Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunAsync(token);
        IMTLCommandBuffer root = command.RootCommandBuffer;
        root.EncodeWait(gate, 1);
        Task<Unit> completed = MetalRenderer.Completed(command).RunAsync(token).AsTask();

        try {
            Assert.True(root.Status is MTLCommandBufferStatus.Committed or MTLCommandBufferStatus.Scheduled);
            renderer.Dispose();
            Assert.False(completed.IsCompleted);
            Assert.All(TextureSamples.Read(output), static pixel => Assert.Equal(Vector4.Zero, pixel));
        } finally {
            gate.SignaledValue = 1;
            await completed;
        }

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(expected, TextureSamples.Read(output));
    }

    [Fact(Timeout = 15000)]
    public async Task WaitingOnAnAlreadyCommittedCommandReportsItsFinishedCopy() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(3, 2, static sample => new Vector4(sample.X * 0.5f, sample.Y, 0.25f, 1f)));
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[extent.Width * extent.Height]);
        MetalRenderer renderer = await MetalRenderer.For(host.Device).RunAsync(token);
        using MPSCommandBuffer command = await renderer.Encode(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunAsync(token);
        command.Commit();

        await MetalRenderer.Completed(command).RunAsync(token);

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(PixelSamples.Create(3, 2, static sample => new Vector4(sample.X, 2f * sample.Y, 0.5f, 1f)), TextureSamples.Read(output));
    }

    [Fact(Timeout = 15000)]
    public async Task AContentHintStandsForTheTexelsItNamesUntilItIsWithdrawn() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4 frame = new(0.25f, 0.5f, 0f, 1f);
        Vector4 repainted = new(1f, 0.25f, 0.75f, 1f);
        Vector4 albedo = new(0.75f, 0.25f, 0.5f, 1f);
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, [frame]);
        using IMTLTexture guide = TextureSamples.Texture(host.Device, extent, [albedo]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, [Vector4.Zero]);
        FrameTextures withdrawn = new(input, output, new Dictionary<GuideRole, IMTLTexture> { [GuideRole.Albedo] = guide }.ToFrozenDictionary());
        FrameTextures hinted = withdrawn with {
            Content = Some(TexturePool.Digest(PixelFrame.Row([frame], colors).ThrowIfFail())),
            GuideContents = new Dictionary<GuideRole, UInt128> { [GuideRole.Albedo] = TexturePool.Digest(PixelFrame.Row([albedo], colors).ThrowIfFail()) }.ToFrozenDictionary(),
        };
        Picture pass = new Picture.Retained(BlendingMode.Normal.Composite(new Picture.Frame(), new Picture.Guide(GuideRole.Albedo), 0.5f, []));
        MetalRenderer renderer = await MetalRenderer.For(host.Device).RunAsync(token);
        async Task<Vector4> BlendedAsync(FrameTextures textures) {
            using MPSCommandBuffer command = await renderer.Encode(pass, textures).RunAsync(token);
            _ = await MetalRenderer.Completed(command).RunAsync(token);
            return Assert.Single(TextureSamples.Read(output));
        }

        Vector4 first = await BlendedAsync(hinted);
        _ = TexturePool.Written(input, PixelFrame.Row([repainted], colors).ThrowIfFail()).ThrowIfFail();
        Vector4 trusted = await BlendedAsync(hinted);
        Vector4 digested = await BlendedAsync(withdrawn);

        Assert.Equal(new Vector4(0.5f, 0.375f, 0.25f, 1f), first);
        Assert.Equal(first, trusted);
        Assert.Equal(new Vector4(0.875f, 0.25f, 0.625f, 1f), digested);
    }
}
