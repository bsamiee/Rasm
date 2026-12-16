using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal.Pipelines;
using Rasm.Telemetry;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

public sealed class PassEncoderTests(TestHost host) {
    [Fact]
    public void DispatchWritesEveryTexelOfANonSquareCallerTarget() {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(sample.X * 0.25f, sample.Y * 0.5f, -0.125f, 0.5f));
        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(sample.X * 0.5f, sample.Y, -0.25f, 0.5f));
        using IMTLTexture input = Texture(host.Device, extent, source);
        using IMTLTexture output = Texture(host.Device, extent, new Vector4[source.Length]);

        using MPSCommandBuffer command = PassEncoder.For(host.Device).Run().Encode(new PixelPass.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();
        command.Commit();
        command.WaitUntilCompleted();

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(expected, Read(output, extent));
    }

    [Fact]
    public async Task WritingBgra8SwizzlesAndClampsExposedChannelsWithoutScalingAlpha() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] source = [new(0.125f, 0.25f, 0f, 0.5f), new(0.75f, -0.5f, 0.375f, 1f)];
        using IMTLTexture input = Texture(host.Device, extent, source);
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.BGRA8Unorm, 2, 1, false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderWrite;
        using IMTLTexture output = Assert.IsAssignableFrom<IMTLTexture>(host.Device.CreateTexture(descriptor));
        using MPSCommandBuffer command = PassEncoder.For(host.Device).Run().Encode(new PixelPass.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();

        _ = await PassEncoder.Completed(command).RunAsync(TestContext.Current.CancellationToken);

        byte[] bytes = new byte[8];
        unsafe {
            fixed (byte* data = bytes)
                output.GetBytes((nint)data, 8, MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
        }
        Assert.Equal<byte>([0, 128, 64, 128, 191, 0, 255, 255], bytes);
    }

    [Fact]
    public unsafe void WritingHalfFloatPreservesHighlightsAndNegativeChannels() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        using IMTLTexture input = Texture(host.Device, extent, [new(0.75f, -0.125f, 0.03125f, 0.5f)]);
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA16Float, 1, 1, false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderWrite;
        using IMTLTexture output = Assert.IsAssignableFrom<IMTLTexture>(host.Device.CreateTexture(descriptor));
        using MPSCommandBuffer command = PassEncoder.For(host.Device).Run().Encode(new PixelPass.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();

        command.Commit();
        command.WaitUntilCompleted();

        Half[] pixel = new Half[4];
        fixed (Half* result = pixel)
            output.GetBytes((nint)result, (nuint)(4 * sizeof(Half)), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
        Assert.Equal<Half>([(Half)1.5f, (Half)(-0.25f), (Half)0.0625f, (Half)0.5f], pixel);
    }

    [Fact(Timeout = 15000)]
    public async Task CancellingAWaitLeavesTheCommittedCommandAbleToFinishItsCopy() {
        CancellationToken test = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        using IMTLTexture input = Texture(host.Device, extent, [new(0.5f, 0.25f, 0.125f, 1f)]);
        using IMTLTexture output = Texture(host.Device, extent, [Vector4.Zero]);
        using IMTLSharedEvent gate = Assert.IsAssignableFrom<IMTLSharedEvent>(host.Device.CreateSharedEvent());
        using MPSCommandBuffer command = PassEncoder.For(host.Device).Run().Encode(new PixelPass.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();
        command.EncodeWait(gate, 1);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(test);
        using EnvIO environment = EnvIO.New(token: stop.Token);
        TaskCompletionSource scheduled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        command.AddScheduledHandler(_ => scheduled.TrySetResult());

        try {
            Task<Fin<Unit>> pending = PassEncoder.Completed(command).RunSafeAsync(environment).AsTask();
            await scheduled.Task.WaitAsync(test);
            await stop.CancelAsync();
            Assert.True((await pending.WaitAsync(test)).RequireFailure().IsCancellation);
            Assert.Equal(Vector4.Zero, Assert.Single(Read(output, extent)));
        } finally {
            gate.SignaledValue = 1;
        }

        command.WaitUntilCompleted();
        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(new Vector4(1f, 0.5f, 0.25f, 1f), Assert.Single(Read(output, extent)));
    }

    [Fact]
    public void ReplacingOnlyTheGuideInvalidatesARetainedPrefix() {
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4 original = new(0.25f, 0.5f, 0f, 1f);
        Vector4 firstGuide = new(1f, 0f, 0.25f, 1f);
        Vector4 nextGuide = new(0f, 0.25f, 1f, 1f);
        using IMTLTexture input = Texture(host.Device, extent, [original]);
        using IMTLTexture guide = Texture(host.Device, extent, [firstGuide]);
        using IMTLTexture output = Texture(host.Device, extent, [Vector4.Zero]);
        FrameTextures textures = new(input, output, new Dictionary<GuideRole, IMTLTexture> { [GuideRole.Albedo] = guide }.ToFrozenDictionary()) {
            Content = Some(TexturePool.Digest(PixelFrame.Row([original], colors).ThrowIfFail())),
            GuideContents = new Dictionary<GuideRole, UInt128> { [GuideRole.Albedo] = TexturePool.Digest(PixelFrame.Row([firstGuide], colors).ThrowIfFail()) }.ToFrozenDictionary(),
        };
        PixelPass blend = BlendingMode.Normal.Composite(new PixelPass.Frame(), new PixelPass.Guide(GuideRole.Albedo), 0.5f, []);
        PixelPass pass = new PixelPass.Retained(blend).Exposed(2f);
        PassEncoder encoder = PassEncoder.For(host.Device).Run();
        using MPSCommandBuffer initial = encoder.Encode(pass, textures).Run();
        initial.Commit();
        initial.WaitUntilCompleted();
        Assert.Equal(new Vector4(2.5f, 1f, 0.5f, 1f), Assert.Single(Read(output, extent)));

        PixelFrame replacement = PixelFrame.Row([nextGuide], colors).ThrowIfFail();
        _ = TexturePool.Written(guide, replacement).ThrowIfFail();
        using MPSCommandBuffer changed = encoder.Encode(pass, textures with {
            GuideContents = new Dictionary<GuideRole, UInt128> { [GuideRole.Albedo] = TexturePool.Digest(replacement) }.ToFrozenDictionary(),
        }).Run();
        changed.Commit();
        changed.WaitUntilCompleted();

        Assert.Equal(new Vector4(0.5f, 1.5f, 2f, 1f), Assert.Single(Read(output, extent)));
    }

    [Fact]
    public async Task IdenticalMetersBeforeAndAfterExposureReadTheirOwnPasses() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => sample.X is 0
            ? new Vector4(0.0625f, 0.0625f, 0.0625f, 1f)
            : new Vector4(0.25f, 0.25f, 0.25f, 1f));
        using IMTLTexture input = Texture(host.Device, extent, source);
        using IMTLTexture output = Texture(host.Device, extent, new Vector4[source.Length]);
        Measurement meter = new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.StandardRgb);
        PixelPass.Frame frame = new();
        PixelPass exposed = frame.Exposed(2f);
        PixelPass.Measured before = new(frame, meter);
        PixelPass.Measured after = new(exposed, meter);
        using MPSCommandBuffer command = PassEncoder.For(host.Device).Run().Encode(exposed.Exposed(-1f), new FrameTextures(input, output, []), readings: [before, after]).Run();

        _ = await PassEncoder.Completed(command).RunAsync(TestContext.Current.CancellationToken);
        HashMap<PixelPass.Measured, MeasuredValue> readings = PassEncoder.Measured(command).ThrowIfFail();

        Assert.Equal(0.1875f, Assert.IsType<MeasuredValue.Statistic>(readings[before]).Value.X, 1e-5f);
        Assert.Equal(0.75f, Assert.IsType<MeasuredValue.Statistic>(readings[after]).Value.X, 1e-5f);
    }

    [Fact]
    public void ASecondReadbackCannotOverwriteTheFirstFramesStorage() {
        PixelExtent extent = PixelExtent.Validated(13, 5).ThrowIfFail();
        Vector4[] original = Samples(extent, 2f);
        Vector4[] changed = Samples(extent, 3f);

        PixelFrame first = PassEncoder.Rendered(Data(original, extent), extent).Run();
        _ = PassEncoder.Rendered(Data(changed, extent), extent).Run();

        Assert.Equal(original, MemoryMarshal.Cast<float, Vector4>(first.Block).ToArray());
    }

    public static TheoryData<ImageFilter> AbandonedFilters { get; } = new() {
        new ImageFilter.Gaussian(8d, WrapMode.Clamp),
        new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false),
    };

    [Theory]
    [MemberData(nameof(AbandonedFilters), DisableDiscoveryEnumeration = true)]
    public void DisposingAnUncommittedFilterLeavesTheCallerTargetUntouched(ImageFilter filter) {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        Vector4[] sentinel = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(-sample.X, -sample.Y, -1f, -1f));
        using IMTLTexture input = Texture(host.Device, extent, source);
        using IMTLTexture output = Texture(host.Device, extent, sentinel);
        PixelPass pass = new PixelPass.Filtered(new PixelPass.Frame(), filter);

        PassEncoder.For(host.Device).Run().Encode(pass, new FrameTextures(input, output, [])).Run().Dispose();

        Assert.Equal(sentinel, Read(output, extent));
    }

    [Fact]
    public void RefusingAnOversizeFilterLeavesTheTargetUntouchedAndUsableForARetry() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        Vector4[] sentinel = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(-sample.X, -sample.Y, -1f, -1f));
        using IMTLTexture input = Texture(host.Device, extent, source);
        using IMTLTexture output = Texture(host.Device, extent, sentinel);
        PixelPass intermediate = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(1.5d, WrapMode.Clamp));
        PixelPass broken = new PixelPass.Filtered(intermediate, new ImageFilter.KuwaharaQuadrants(new VaryingNumber(20_000f)));

        PassEncoder encoder = PassEncoder.For(host.Device).Run();
        FrameTextures textures = new(input, output, []);

        Expect.FailedReason(encoder.Encode(broken, textures).RunSafe(), MetalReason.Oversize);
        Assert.Equal(sentinel, Read(output, extent));
        using MPSCommandBuffer retry = encoder.Encode(new PixelPass.Frame().Exposed(1f), textures).Run();
        retry.Commit();
        retry.WaitUntilCompleted();

        Assert.Equal(source.Select(static pixel => new Vector4(2f * pixel.AsVector3(), pixel.W)), Read(output, extent));
    }

    [Fact]
    public void RefusingAMismatchedTargetPreservesTheCallerPixels() {
        PixelExtent inputSize = PixelExtent.Validated(4, 3).ThrowIfFail();
        PixelExtent outputSize = PixelExtent.Validated(3, 4).ThrowIfFail();
        Vector4[] source = Samples(inputSize, 1f);
        Vector4[] sentinel = Samples(outputSize, -1f);
        using IMTLTexture input = Texture(host.Device, inputSize, source);
        using IMTLTexture output = Texture(host.Device, outputSize, sentinel);

        Expect.FailedReason(PassEncoder.For(host.Device).Run().Encode(new PixelPass.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunSafe(), MetalReason.Mismatch);

        Assert.Equal(sentinel, Read(output, outputSize));
    }

    [Theory]
    [InlineData(646)]
    [InlineData(int.MaxValue)]
    public void BakingRefusesACubeWhoseNodesCannotFitInASingleTexture(int size) {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());

        Expect.FailedReason(PassEncoder.Bake(LutSpace.Of(linear), size, static pass => pass, linear.Gamut, linear).RunSafe(), MetalReason.Oversize);
    }

    [Fact]
    public void BakingRefusesALatticeWithOnlyOneNodePerChannel() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());

        Expect.FailedReason(PassEncoder.Bake(LutSpace.Of(linear), 1, static pass => pass, linear.Gamut, linear).RunSafe(), ImagingReason.Range);
    }

    [Fact]
    public void BakingAFoldedLatticePreservesItsInteriorSamplesAcrossTextureRows() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        Matrix4x4 grade = Matrix4x4.CreateScale(0.5f, 0.25f, 0.75f) with { Translation = new(0.125f, 0f, -0.0625f) };
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] samples = [new(0.375f, 0.625f, 0.125f, 1f), new(0.875f, 0.125f, 0.625f, 1f)];

        ColorTransform baked = PassEncoder.Bake(LutSpace.Of(linear), 33, pass => new PixelPass.Point(pass, new ColorTransform.Affine(grade)), linear.Gamut, linear).Run();
        PixelFrame result = PassEncoder.Rendered(new PixelPass.Point(Data(samples, extent), baked), extent).Run();

        Expect.Close([new Vector4(0.3125f, 0.15625f, 0.03125f, 1f), new Vector4(0.5625f, 0.03125f, 0.40625f, 1f)],
            MemoryMarshal.Cast<float, Vector4>(result.Block), 1e-5f);
    }

    [Fact]
    public void BakingWithAShaperPreservesOverRangeLinearLightWhenEvaluated() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorTransform shaper = new ColorTransform.Affine(Matrix4x4.CreateScale(0.25f));
        ColorTransform unshaper = new ColorTransform.Affine(Matrix4x4.CreateScale(4f));
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        Vector4[] source = [new(0.125f, 3f, 1.5f, 1f), new(2.5f, 0.25f, 3.5f, 1f)];

        ColorTransform baked = PassEncoder.Bake(new LutSpace(linear, shaper, unshaper), 5, static pass => pass.Exposed(-1f), linear.Gamut, linear).Run();
        PixelFrame result = PassEncoder.Rendered(new PixelPass.Point(Data(source, extent), baked), extent).Run();

        Expect.Close([new Vector4(0.0625f, 1.5f, 0.75f, 1f), new Vector4(1.25f, 0.125f, 1.75f, 1f)],
            MemoryMarshal.Cast<float, Vector4>(result.Block), 1e-5f);
    }

    internal static Vector4[] Samples(PixelExtent extent, float scale)
        => PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(scale * (1 << (sample.Index % 5)), sample.X * 0.25f, sample.Y * 0.5f, 0.25f));

    internal static PixelPass Data(Vector4[] pixels, PixelExtent extent)
        => PixelPass.Of(new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated), PixelSamples.Fill(pixels)));

    internal static unsafe IMTLTexture Texture(IMTLDevice device, PixelExtent extent, ReadOnlySpan<Vector4> pixels) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite;
        IMTLTexture? texture = device.CreateTexture(descriptor);
        Assert.NotNull(texture);
        fixed (Vector4* start = pixels)
            texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)start, (nuint)(extent.Width * sizeof(Vector4)));
        return texture;
    }

    internal static unsafe Vector4[] Read(IMTLTexture texture, PixelExtent extent) {
        Vector4[] pixels = new Vector4[extent.Width * extent.Height];
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, (nuint)(extent.Width * sizeof(Vector4)), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
        return pixels;
    }
}

[CollectionDefinition(DisableParallelization = true)]
public sealed class ExclusiveEncoderCollection;

[Collection<ExclusiveEncoderCollection>]
public sealed class EncoderQueueTests(TestHost host) {
    [Fact(Timeout = 15000)]
    public async Task RetiringTheEncoderKeepsAnUnfinishedCommandsResourcesAlive() {
        PixelExtent extent = PixelExtent.Validated(7, 3).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y * 0.5f, 0.75f, 1f));
        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X * 2f, sample.Y, 1.5f, 1f));
        using PassEncoder encoder = PassEncoder.For(host.Device).Run();
        using IMTLTexture input = PassEncoderTests.Texture(host.Device, extent, source);
        using IMTLTexture output = PassEncoderTests.Texture(host.Device, extent, new Vector4[source.Length]);
        using IMTLSharedEvent gate = Assert.IsAssignableFrom<IMTLSharedEvent>(host.Device.CreateSharedEvent());
        using MPSCommandBuffer command = encoder.Encode(new PixelPass.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();
        command.EncodeWait(gate, 1);
        TaskCompletionSource scheduled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        command.AddScheduledHandler(_ => scheduled.TrySetResult());
        command.Commit();

        try {
            await scheduled.Task.WaitAsync(TestContext.Current.CancellationToken);
            Assert.NotEqual(MTLCommandBufferStatus.Completed, command.Status);
            encoder.Dispose();
        } finally {
            gate.SignaledValue = 1;
            command.WaitUntilCompleted();
        }

        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        Assert.Equal(expected, PassEncoderTests.Read(output, extent));
    }

    [Fact(Timeout = 15000)]
    public async Task ContentHintsForTheFrameAndGuideAllowEncodingWhileTheQueueIsBlocked() {
        PixelContent.Colors colors = new(AlphaConvention.Associated);
        Vector4 frame = new(0.25f, 0.5f, 0f, 1f);
        Vector4 albedo = new(0.75f, 0.25f, 0.5f, 1f);
        PixelFrame pixels = PixelFrame.Row([frame], colors).ThrowIfFail();
        PixelFrame guidePixels = PixelFrame.Row([albedo], colors).ThrowIfFail();
        PixelExtent extent = pixels.Extent;
        PassEncoder encoder = PassEncoder.For(host.Device).Run();
        using IMTLTexture input = PassEncoderTests.Texture(host.Device, extent, [frame]);
        using IMTLTexture guide = PassEncoderTests.Texture(host.Device, extent, [albedo]);
        using IMTLTexture output = PassEncoderTests.Texture(host.Device, extent, [Vector4.Zero]);
        FrameTextures textures = new(input, output, new Dictionary<GuideRole, IMTLTexture> { [GuideRole.Albedo] = guide }.ToFrozenDictionary()) {
            Content = Some(TexturePool.Digest(pixels)),
            GuideContents = new Dictionary<GuideRole, UInt128> { [GuideRole.Albedo] = TexturePool.Digest(guidePixels) }.ToFrozenDictionary(),
        };
        PixelPass blend = BlendingMode.Normal.Composite(new PixelPass.Frame(), new PixelPass.Guide(GuideRole.Albedo), 0.5f, []);
        PixelPass pass = new PixelPass.Retained(blend);
        using IMTLSharedEvent gate = Assert.IsAssignableFrom<IMTLSharedEvent>(host.Device.CreateSharedEvent());
        using IMTLCommandBuffer blocker = Assert.IsAssignableFrom<IMTLCommandBuffer>(encoder.Queue.CommandBuffer());
        blocker.EncodeWait(gate, 1);
        blocker.Commit();
        TaskCompletionSource returned = new(TaskCreationOptions.RunContinuationsAsynchronously);

        Task<MTLCommandBufferStatus> submission = Task.Run(() => {
            using MPSCommandBuffer command = encoder.Encode(pass, textures).Run();
            _ = returned.TrySetResult();
            command.Commit();
            command.WaitUntilCompleted();
            return command.Status;
        });
        try {
            _ = await Task.WhenAny(returned.Task, submission).WaitAsync(TestContext.Current.CancellationToken);
            Assert.True(returned.Task.IsCompletedSuccessfully);
        } finally {
            gate.SignaledValue = 1;
            _ = await submission;
        }

        Assert.Equal(MTLCommandBufferStatus.Completed, await submission);
        Assert.Equal(new Vector4(0.5f, 0.375f, 0.25f, 1f), Assert.Single(PassEncoderTests.Read(output, extent)));
    }
}
