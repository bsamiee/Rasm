using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Metal;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MetalRendererTests(TestHost host) {
    private static Vector4[] Samples(PixelExtent extent, float scale)
        => PixelSamples.Create(extent.Width, extent.Height, sample => new Vector4(scale * (1 << (sample.Index % 5)), sample.X * 0.25f, sample.Y * 0.5f, 0.25f));

    // --- [WRITES]

    [Theory]
    [InlineData(MTLTextureUsage.ShaderWrite)]
    [InlineData(MTLTextureUsage.RenderTarget)]
    public async Task WritingBgra8ConvertsOnlyTheRequestedRegionAndPreservesAlpha(MTLTextureUsage usage) {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Rectangle region = new(1, 0, 2, 2);
        Vector4 untouched = new(0.125f, 0.25f, 0f, 0.5f);
        Vector4[] source = [untouched, new(0.125f, 0.25f, 0f, 0.5f), new(0.75f, -0.5f, 0.375f, 1f),
            untouched, new(0.25f, 0.375f, 0.125f, 0.75f), new(0.625f, 0.125f, -0.25f, 0.5f)];
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Allocate(host.Device, extent, MTLPixelFormat.BGRA8Unorm, usage);
        FrameTextures frame = new(input, output, []) { Region = Some(region) };
        _ = await TestHost.Drawn(new Picture.Frame(), frame with { Region = None }).RunTestAsync();

        _ = await TestHost.Drawn(new Picture.Frame().Exposed(1f), frame).RunTestAsync();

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

        _ = TestHost.Drawn(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).Run();

        Assert.Equal([
            (Half)1.5f, (Half)(-0.25f), (Half)0.0625f, (Half)0.5f, (Half)4f, (Half)0.25f, (Half)(-1f), (Half)0.25f,
            (Half)(-4f), (Half)2f, (Half)0.75f, (Half)1f, (Half)0f, (Half)(-0.5f), (Half)8f, (Half)0.125f,
        ], TextureSamples.ReadRgba16(output));
    }

    // --- [SUBMISSIONS]

    [Fact(Timeout = 15000)]
    public async Task CancellingAWaitLeavesTheWorkRunningForAnotherWait() {
        PixelExtent extent = PixelExtent.Single;
        using IMTLTexture pending = host.Texture(extent, new(0.5f, 0.25f, 0.125f, 1f));
        using IMTLTexture input = host.Texture(extent);
        using IMTLTexture output = host.Texture(extent);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        await TestHost.HeldAsync(pending, input, async held => {
            using Submission submission = await TestHost.Renderer.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunTestAsync();
            Task<OperationCanceledException> first = Assert.ThrowsAnyAsync<OperationCanceledException>(() => submission.Completed.RunAsync(stop.Token).AsTask());
            await stop.CancelAsync();
            _ = await first;
            Assert.Equal(Vector4.Zero, Assert.Single(TextureSamples.Read(output)));

            held.Release();
            _ = await submission.Completed.RunTestAsync();
        });

        Assert.Equal(new Vector4(1f, 0.5f, 0.25f, 1f), Assert.Single(TextureSamples.Read(output)));
    }

    [Fact(Timeout = 15000)]
    public async Task ACommandItsOwnerCommittedIsWaitedForAsASubmission() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        using IMTLTexture pending = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = host.Texture(extent);
        await TestHost.HeldAsync(pending, output, async held => {
            using Submission submission = await Submission.Of(held.Command).RunAsync(token);
            held.Release();
            _ = await submission.Completed.RunAsync(token);
        });

        Assert.Equal(source, TextureSamples.Read(output));
    }

    [Fact]
    public async Task IdenticalMetersBeforeAndAfterExposureReadTheirOwnPasses() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => sample.X is 0
            ? new Vector4(0.0625f, 0.0625f, 0.0625f, 1f)
            : new Vector4(0.25f, 0.25f, 0.25f, 1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = host.Texture(extent);
        Measurement.Luminance meter = new(FrameStatistic.MeanColor);
        Picture.Frame frame = new();
        Picture exposed = frame.Exposed(2f);
        Reading<(Vector4 Before, Vector4 After)> reading = (frame.Read(meter), exposed.Read(meter)).Apply(static (before, after) => (Before: before, After: after)).As();

        using Submission submission = await TestHost.Renderer.Submit(exposed.Exposed(-1f), new FrameTextures(input, output, []), reading.Reads).RunTestAsync();
        (Vector4 before, Vector4 after) = await submission.Measured(reading).RunTestAsync();

        Expect.Close(new Vector4(new Vector3(0.1875f), source.Length), before, 1e-5d);
        Expect.Close(new Vector4(new Vector3(0.75f), source.Length), after, 1e-5d);
        Assert.Equal(source.Select(static pixel => new Vector4(2f * pixel.AsVector3(), pixel.W)), TextureSamples.Read(output));
        _ = await Expect.FailReasonAsync(submission.Measured(frame.Read(new Measurement.Luminance(FrameStatistic.White)).ToOption()), MetalReason.Missing);
    }

    [Fact]
    public async Task SuccessiveObjectMasksKeepIdentifiersThatRoundToTheSameFloat() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelContent.Values labels = new() { Whole = true };
        uint[] expected = [0, 16_777_216, uint.MaxValue, 3, 4, 5];
        uint[] changed = [0, 16_777_217, uint.MaxValue - 1, 3, 4, 5];

        PixelFrame first = await ReadAsync(expected);
        PixelFrame second = await ReadAsync(changed);

        Assert.Equal(labels, first.Content);
        Assert.Equal(labels, second.Content);
        Assert.Equal(expected, Assert.Single(first.UInt32Samples.ToSeq()).ToArray().Cast<uint>());
        Assert.Equal(changed, Assert.Single(second.UInt32Samples.ToSeq()).ToArray().Cast<uint>());

        ValueTask<PixelFrame> ReadAsync(uint[] mask) {
            PixelFrame frame = PixelFrame.Integers(new ReadOnlyMemory2D<uint>(mask, extent.Height, extent.Width), extent).ThrowIfFail();
            return TestHost.Renderer.Rendered(Picture.Of(frame.As(labels))).RunTestAsync();
        }
    }

    [Fact]
    public void ASecondReadbackCannotOverwriteTheFirstFramesStorage() {
        PixelExtent extent = PixelExtent.Validated(13, 5).ThrowIfFail();
        Vector4[] original = Samples(extent, 2f);
        Vector4[] changed = Samples(extent, 3f);

        PixelFrame first = TestHost.Renderer.Rendered(TextureSamples.Pass(original, extent), extent).Run();
        PixelFrame second = TestHost.Renderer.Rendered(TextureSamples.Pass(changed, extent), extent).Run();

        Vector4[] kept = [.. first.View.Span];
        Vector4[] latest = [.. second.View.Span];
        Assert.Equal(original, kept);
        Assert.Equal(changed, latest);
    }

    // --- [HOST_COMMANDS]

    [Fact]
    public void ADeviceRetriesARefusedResourceAndKeepsTheFirstSuccess() {
        object key = new();
        List<IMTL4CommandQueue> refused = [];
        using MetalRenderer renderer = TestHost.Renderer.With().Run();

        Assert.Same(key, Expect.FailedReason(renderer.Opened(key, Refuse), MetalReason.Refused).Subject);
        IMTLTexture opened = renderer.Opened(key, _ => Fin.Succ(host.Texture(PixelExtent.Single))).ThrowIfFail();

        Assert.Same(opened, TestHost.Renderer.Opened(key, Refuse).ThrowIfFail());
        _ = Assert.Single(refused);

        Fin<IMTLTexture> Refuse(IMTL4CommandQueue queue) {
            refused.Add(queue);
            return Fault.Of(MetalReason.Refused, key);
        }
    }

    [Fact]
    public void ABufferItsHostDropsGivesBackWhatItHeldAndLeavesItsTargetAsItWas() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        TextureShape shape = new(extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead);
        Vector4[] sentinel = Samples(extent, -1f);
        using TexturePool pool = new(host.Device);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, Samples(extent, 1f));
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, sentinel);
        FrameTextures frame = new(input, output, []);
        _ = TestHost.Renderer.Prepare(new Picture.Frame().Exposed(1f), frame).Run();

        NativeHandle held = Dropped();
        using TextureLease returned = pool.Leased(shape).ThrowIfFail();

        Assert.Equal(held, returned.Texture.Handle);
        Assert.Equal(sentinel, TextureSamples.Read(output));

        NativeHandle Dropped() {
            using NSAutoreleasePool scope = new();
            using IMTLCommandBuffer commands = TestHost.CommandBuffer();
            _ = TestHost.Renderer.Encode(new Picture.Frame().Exposed(1f), frame, commands).ThrowIfFail();
            using TextureLease lease = pool.Leased(shape).ThrowIfFail();
            NativeHandle used = lease.UsedBy(new GpuCommands(commands)).Handle;
            lease.Dispose();
            using TextureLease meanwhile = pool.Leased(shape).ThrowIfFail();
            Assert.NotEqual(used, meanwhile.Texture.Handle);
            return used;
        }
    }

    [Fact]
    public void ACommittedBufferIsRefusedAndItsSignalNeverGoesBack() {
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, Samples(extent, 1f));
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, Samples(extent, 2f));
        using IMTLSharedEvent ended = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLCommandBuffer commands = TestHost.CommandBuffer();
        ended.SignaledValue = 5;
        commands.Commit();

        Fin<Unit> encoded = TestHost.Renderer.Encode(new Picture.Frame(), new FrameTextures(input, output, []) { Signals = [(ended, 3UL)] }, commands);

        _ = Expect.FailedReason(encoded, MetalReason.Refused);
        Assert.Equal(5UL, ended.SignaledValue);
    }

    // --- [UNWRITTEN_TARGETS]

    [Fact(Timeout = 15000)]
    public async Task CancellingARenderThatRestsLeavesItsTargetAndNeverHoldsUpAFrame() {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        Vector4[] sentinel = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(-sample.X, -sample.Y, -1f, -1f));
        using IMTLTexture pending = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, sentinel);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, sentinel);
        using IMTLTexture shown = TextureSamples.Texture(host.Device, extent, sentinel);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Picture pass = new Picture.Filtered(new Picture.Frame().Exposed(1f), new ImageFilter.Gaussian(8d, WrapMode.Clamp)).Exposed(1f);
        WorkPace resting = WorkPace.Validated(NodaTime.Duration.FromNanoseconds(1), 0.5d).ThrowIfFail();
        await TestHost.HeldAsync(pending, input, async held => {
            Task<OperationCanceledException> export = Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
                TestHost.Renderer.Submit(pass, new FrameTextures(input, output, []) { Pace = resting }).RunAsync(stop.Token).AsTask());
            using Submission frame = await TestHost.Renderer.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, shown, [])).RunTestAsync();
            Assert.False(export.IsCompleted);

            await stop.CancelAsync();
            _ = await export;
            held.Release();
            _ = await frame.Completed.RunTestAsync();
        });

        Assert.Equal(source.Select(static pixel => new Vector4(2f * pixel.AsVector3(), pixel.W)), TextureSamples.Read(shown));
        Assert.Equal(sentinel, TextureSamples.Read(output));
    }

    [Theory]
    [InlineData(MTLTextureUsage.ShaderWrite)]
    [InlineData(MTLTextureUsage.RenderTarget)]
    public void CuttingWorkIntoTheShortestCommandsKeepsEveryPixel(MTLTextureUsage usage) {
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Picture pass = new Picture.Transformed(new Picture.Filtered(new Picture.Frame().Exposed(1f), new ImageFilter.Gaussian(1.5d, WrapMode.Clamp)),
            new ColorTransform.Exponent(ExponentStyle.Basic, new(1.25f)));
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, Samples(extent, 1f));

        Assert.Equal(Paced(WorkPace.Frame), Paced(WorkPace.Validated(NodaTime.Duration.FromNanoseconds(1), 1d).ThrowIfFail()));

        Vector4[] Paced(WorkPace pace) {
            using IMTLTexture output = TextureSamples.Allocate(host.Device, extent, MTLPixelFormat.RGBA32Float, usage);
            _ = TestHost.Drawn(pass, new FrameTextures(input, output, []) { Pace = pace }).Run();
            return TextureSamples.Read(output);
        }
    }

    public static TheoryData<Picture, PixelExtent, MetalReason> RefusedPictures { get; } = new() {
        {
            new Picture.Filtered(new Picture.Filtered(new Picture.Filtered(new Picture.Frame(), new ImageFilter.Gaussian(1.5d, WrapMode.Clamp)),
                new ImageFilter.Scale(PixelExtent.Validated(ShadingTypes.shading_grid_longest_side + 1, 4).ThrowIfFail(), Resampling.Linear)), new ImageFilter.Crop(new(0, 0, 8, 4))),
            PixelExtent.Validated(8, 4).ThrowIfFail(), MetalReason.Oversize
        },
        { new Picture.Frame().Exposed(1f), PixelExtent.Validated(4, 8).ThrowIfFail(), MetalReason.Mismatch },
    };

    [Theory]
    [MemberData(nameof(RefusedPictures), DisableDiscoveryEnumeration = true)]
    public void ARefusedPictureLeavesItsTargetAsItWasAndReadyForAnother(Picture picture, PixelExtent target, MetalReason reason) {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Vector4[] sentinel = Samples(target, -1f);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, Samples(extent, 1f));
        using IMTLTexture output = TextureSamples.Texture(host.Device, target, sentinel);

        FrameTextures frame = new(input, output, []);
        _ = Expect.FailedReason(TestHost.Drawn(picture, frame).RunSafe(), reason);

        Assert.Equal(sentinel, TextureSamples.Read(output));
        Vector4[] replacement = Samples(target, 1f);
        _ = TestHost.Drawn(TextureSamples.Pass(replacement, target), frame).Run();
        Assert.Equal(replacement, TextureSamples.Read(output));
    }

    // --- [EFFECTS]

    [Fact]
    public async Task APictureFormedForADisplayComesBackEncodedForItAndAnExposedOneStaysAsItWas() {
        PixelContent.Colors light = new(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb));
        PixelFrame scene = PixelFrame.Row([new(0.25f, 0.25f, 0.25f, 1f)], light).ThrowIfFail();

        PixelFrame formed = await scene.With(TestHost.Renderer, new ImageFormation(ToneMapping.PbrNeutral)).RunTestAsync();
        PixelFrame exposed = await scene.With(TestHost.Renderer, new SceneExposure(1f)).RunTestAsync();

        Assert.Equal(Some(ColorEncoding.Srgb), formed.Content.Encoding);
        Assert.Equal(light.Encoding, exposed.Content.Encoding);
        Expect.Close(new Vector4(0.4956f, 0.4956f, 0.4956f, 1f), formed.View.Span[0, 0], 2e-3);
        Expect.Close(new Vector4(0.5f, 0.5f, 0.5f, 1f), exposed.View.Span[0, 0], 1e-3);
    }

    [Fact]
    public void AMeasuredWhiteShowsTheSameLightAsThatWhiteStatedWhenTheCurveRunsInAnotherGamut() {
        PixelExtent extent = PixelExtent.Validated(2, 2).ThrowIfFail();
        ColorEncoding working = ColorEncoding.Linear(Gamut.StandardRgb);
        Vector3 light = new(0.25f, 0.5f, 4f);
        Picture source = extent.Solid(new Vector4(light, 1f));

        Vector4[] stated = Shown(Vector3.Dot(Gamut.StandardRgb.Luminance, light));
        Vector4[] measured = Shown(FrameStatistic.Maximum);

        Expect.Close(stated, measured, 2e-3f);

        Vector4[] Shown(WhiteLevel white) {
            ViewTransform view = ViewTransform.Curve(Gamut.Rec2020, new ToneCurveShape.Reinhard(white)).ThrowIfFail();
            return [.. TestHost.Renderer.Rendered(new Picture.Transformed(source, view.Formed(working, working)), extent).Run().View.Span];
        }
    }
}

public sealed class RendererOwnershipTests(TestHost host) {
    [Fact(Timeout = 15000)]
    public async Task OpeningADeferredPictureCanReleaseTheCallersLeaseOnTheTarget() {
        Vector4 highlight = new(3.25f, -0.125f, 0.75f, 0.5f);
        PixelFrame strip = PixelFrame.Row([Vector4.One, highlight], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail();
        PixelReader reader = strip;
        using IMTLTexture input = host.Texture(strip.Extent);
        using IMTLTexture output = host.Texture(strip.Extent, Vector4.UnitW);
        using TextureLease target = TextureLease.Lent(output);
        Picture picture = new Picture.Image(new PixelSource.Deferred(strip.Digest, strip.Content, IO.lift(target.Dispose).Map(_ => reader)));
        FrameTextures frame = new(input, target, []) { Region = Some(new Rectangle(1, 0, 1, 1)) };

        _ = await TestHost.Drawn(picture, frame).RunAsync(TestContext.Current.CancellationToken);

        _ = Assert.Throws<ObjectDisposedException>(() => target.Texture);
        Assert.Equal([Vector4.UnitW, highlight], TextureSamples.Read(output));
    }

    [Fact(Timeout = 15000)]
    public async Task AQueuedFrameKeepsItsUploadUntilTheGpuFinishesReadingIt() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(sample.X, sample.Y, 0.125f, 0.5f));
        PixelFrame upload = TextureSamples.Frame(source, extent);
        PixelFrame replacement = TextureSamples.Frame(PixelSamples.Create(extent.Width, extent.Height, Vector4.One), extent);
        using TexturePool pool = new(host.Device);
        using TextureLease input = pool.Leased(upload).ThrowIfFail();
        NativeHandle original = input.Texture.Handle;
        using IMTLTexture output = host.Texture(extent);
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        FrameTextures frame = new(input, output, []) { Waits = [(gate, 1UL)] };
        try {
            using Submission submitted = await TestHost.Renderer.Submit(new Picture.Frame().Exposed(1f), frame).RunAsync(token);
            input.Dispose();
            using TextureLease next = pool.Leased(replacement).ThrowIfFail();
            gate.SignaledValue = 1;
            _ = await submitted.Completed.RunAsync(token);

            Assert.NotEqual(original, next.Texture.Handle);
            Assert.Equal(source.Select(static pixel => new Vector4(pixel.AsVector3() * 2f, pixel.W)), TextureSamples.Read(output));
            using TextureLease returned = pool.Leased(upload).ThrowIfFail();
            Assert.Equal(original, returned.Texture.Handle);
        } finally {
            gate.SignaledValue = 1;
        }
    }

    [Fact(Timeout = 15000)]
    public async Task ClosingARendererEndsNeitherItsOwnUnfinishedWorkNorThatOfAnother() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTLTexture pending = host.Texture(PixelExtent.Single, new(0.25f, 0.5f, 0.75f, 1f));
        using IMTLTexture input = host.Texture(PixelExtent.Single);
        using IMTLTexture closing = host.Texture(PixelExtent.Single);
        using IMTLTexture staying = host.Texture(PixelExtent.Single);
        using MetalRenderer closed = await MetalRenderer.For(host.Device).RunAsync(token);
        using MetalRenderer open = await closed.With(pace: WorkPace.Frame).RunAsync(token);
        await TestHost.HeldAsync(pending, input, async held => {
            using Submission submitted = await closed.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, closing, [])).RunAsync(token);

            closed.Dispose();

            Fin<Submission> refused = await Expect.RunSafeAsync(closed.Submit(new Picture.Frame(), new FrameTextures(input, closing, [])));
            using Submission kept = await open.Submit(new Picture.Frame().Exposed(2f), new FrameTextures(input, staying, [])).RunAsync(token);
            Assert.Equal(Vector4.Zero, Assert.Single(TextureSamples.Read(closing)));
            held.Release();
            _ = await submitted.Completed.RunAsync(token);
            _ = await kept.Completed.RunAsync(token);
            Assert.True(refused.RequireFailure().HasException<ObjectDisposedException>());
        });

        Assert.Equal(new Vector4(0.5f, 1f, 1.5f, 1f), Assert.Single(TextureSamples.Read(closing)));
        Assert.Equal(new Vector4(1f, 2f, 3f, 1f), Assert.Single(TextureSamples.Read(staying)));
    }

    [Theory(Timeout = 15000)]
    [InlineData(false, 0.875f, 0.25f, 0.625f)]
    [InlineData(true, 0.625f, 0.375f, 0.375f)]
    public async Task APictureOfATextureIsKeptWhileItsLeaseStatesTheSameContent(bool guided, float red, float green, float blue) {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTLTexture input = host.Texture(PixelExtent.Single, new(0.25f, 0.5f, 0f, 1f));
        using IMTLTexture guide = host.Texture(PixelExtent.Single, new(0.75f, 0.25f, 0.5f, 1f));
        using IMTLTexture output = host.Texture(PixelExtent.Single);
        using TextureLease statedFrame = await TestHost.Renderer.Identified(input).RunAsync(token);
        using TextureLease statedGuide = await TestHost.Renderer.Identified(guide).RunAsync(token);
        IMTLTexture painted = guided ? guide : input;
        Picture pass = new Picture.Retained(BlendingMode.Normal.Composite(new Picture.Frame(), new Picture.Guide(PlaneRole.Albedo), 0.5f, []));

        Vector4 first = await BlendedAsync(statedFrame, statedGuide);
        _ = TexturePool.Written(painted, PixelFrame.Row([new(1f, 0.25f, 0.75f, 1f)], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail()).ThrowIfFail();
        Vector4 trusted = await BlendedAsync(statedFrame, statedGuide);
        Vector4 unstated = await BlendedAsync(input, guide);
        Vector4 settled = await BlendedAsync(input, guide, settled: true);
        using TextureLease restated = await TestHost.Renderer.Identified(painted).RunAsync(token);
        Vector4 stated = await (guided ? BlendedAsync(statedFrame, restated) : BlendedAsync(restated, statedGuide));

        Assert.Equal(new Vector4(0.5f, 0.375f, 0.25f, 1f), first);
        Assert.Equal(first, trusted);
        Assert.Equal(new Vector4(red, green, blue, 1f), unstated);
        Assert.Equal((unstated, unstated), (settled, stated));

        async Task<Vector4> BlendedAsync(FrameTexture read, FrameTexture guiding, bool settled = false) {
            FrozenDictionary<PlaneRole, FrameTexture> guides = new Dictionary<PlaneRole, FrameTexture> { [PlaneRole.Albedo] = guiding }.ToFrozenDictionary();
            _ = await TestHost.Drawn(pass, new FrameTextures(read, output, guides) { Settled = settled }).RunAsync(token);
            return Assert.Single(TextureSamples.Read(output));
        }
    }
}
