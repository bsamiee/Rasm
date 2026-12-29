using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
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
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Rectangle region = new(1, 0, 2, 2);
        Vector4 untouched = new(0.125f, 0.25f, 0f, 0.5f);
        Vector4[] source = [untouched, new(0.125f, 0.25f, 0f, 0.5f), new(0.75f, -0.5f, 0.375f, 1f),
            untouched, new(0.25f, 0.375f, 0.125f, 0.75f), new(0.625f, 0.125f, -0.25f, 0.5f)];
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Allocate(host.Device, extent, MTLPixelFormat.BGRA8Unorm, usage);
        FrameTextures frame = new(input, output, []) { Region = Some(region) };
        _ = await TestHost.Drawn(new Picture.Frame(), frame with { Region = None }).RunAsync(token);

        _ = await TestHost.Drawn(new Picture.Frame().Exposed(1f), frame).RunAsync(token);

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
        CancellationToken test = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(1, 1).ThrowIfFail();
        using IMTLTexture pending = TextureSamples.Texture(host.Device, extent, [new(0.5f, 0.25f, 0.125f, 1f)]);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, [Vector4.Zero]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, [Vector4.Zero]);
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLCommandBuffer held = TestHost.Held(gate, pending, input);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(test);
        try {
            using Submission submission = await TestHost.Renderer.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, [])).RunAsync(test);
            Task<OperationCanceledException> first = Assert.ThrowsAnyAsync<OperationCanceledException>(() => submission.Completed.RunAsync(stop.Token).AsTask());
            await stop.CancelAsync();
            _ = await first;
            Assert.Equal(Vector4.Zero, Assert.Single(TextureSamples.Read(output)));

            gate.SignaledValue = 1;
            _ = await submission.Completed.RunAsync(test);
        } finally {
            gate.SignaledValue = 1;
        }

        Assert.Equal(new Vector4(1f, 0.5f, 0.25f, 1f), Assert.Single(TextureSamples.Read(output)));
    }

    [Fact(Timeout = 15000)]
    public async Task ACommandItsOwnerCommittedIsWaitedForAsASubmission() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(3, 2).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        using IMTLTexture pending = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, new Vector4[source.Length]);
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using Submission submission = await Submission.Of(TestHost.Held(gate, pending, output)).RunAsync(token);
        gate.SignaledValue = 1;

        _ = await submission.Completed.RunAsync(token);

        Assert.Equal(source, TextureSamples.Read(output));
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
        Measurement.Luminance meter = new(FrameStatistic.MeanColor);
        Picture.Frame frame = new();
        Picture exposed = frame.Exposed(2f);
        Reading<(Vector4 Before, Vector4 After)> reading = (frame.Read(meter), exposed.Read(meter)).Apply(static (before, after) => (Before: before, After: after)).As();

        using Submission submission = await TestHost.Renderer.Submit(exposed.Exposed(-1f), new FrameTextures(input, output, []), reading.Reads).RunAsync(token);
        (Vector4 before, Vector4 after) = await submission.Measured(reading).RunAsync(token);

        Assert.Equal(0.1875f, before.X, 1e-5f);
        Assert.Equal(0.75f, after.X, 1e-5f);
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

    // --- [HOST_COMMANDS]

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
            using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(TestHost.Renderer.Queue.CommandBuffer(), exactMatch: false);
            _ = TestHost.Renderer.Encode(new Picture.Frame().Exposed(1f), frame, commands).ThrowIfFail();
            TextureLease lease = pool.Leased(shape).ThrowIfFail();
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
        using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(TestHost.Renderer.Queue.CommandBuffer(), exactMatch: false);
        ended.SignaledValue = 5;
        commands.Commit();

        Fin<Unit> encoded = TestHost.Renderer.Encode(new Picture.Frame(), new FrameTextures(input, output, []) { Signals = [(ended, 3UL)] }, commands);

        _ = Expect.FailedReason(encoded, MetalReason.Refused);
        Assert.Equal(5UL, ended.SignaledValue);
    }

    // --- [UNWRITTEN_TARGETS]

    [Fact(Timeout = 15000)]
    public async Task CancellingARenderThatRestsLeavesItsTargetAndNeverHoldsUpAFrame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(19, 7).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        Vector4[] sentinel = PixelSamples.Create(extent.Width, extent.Height, static sample => new Vector4(-sample.X, -sample.Y, -1f, -1f));
        using IMTLTexture pending = TextureSamples.Texture(host.Device, extent, source);
        using IMTLTexture input = TextureSamples.Texture(host.Device, extent, sentinel);
        using IMTLTexture output = TextureSamples.Texture(host.Device, extent, sentinel);
        using IMTLTexture shown = TextureSamples.Texture(host.Device, extent, sentinel);
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLCommandBuffer held = TestHost.Held(gate, pending, input);
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        Picture pass = new Picture.Filtered(new Picture.Frame().Exposed(1f), new ImageFilter.Gaussian(8d, WrapMode.Clamp)).Exposed(1f);
        WorkPace resting = WorkPace.Validated(NodaTime.Duration.FromNanoseconds(1), 0.5d).ThrowIfFail();
        try {
            Task<OperationCanceledException> export = Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
                TestHost.Renderer.Submit(pass, new FrameTextures(input, output, []) { Pace = resting }).RunAsync(stop.Token).AsTask());
            using Submission frame = await TestHost.Renderer.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, shown, [])).RunAsync(token);
            Assert.False(export.IsCompleted);

            await stop.CancelAsync();
            _ = await export;
            gate.SignaledValue = 1;
            _ = await frame.Completed.RunAsync(token);
        } finally {
            gate.SignaledValue = 1;
        }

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
                new ImageFilter.Scale(PixelExtent.Validated(TexturePool.MaximumExtent + 1, 4).ThrowIfFail(), Resampling.Linear)), new ImageFilter.Crop(new(0, 0, 8, 4))),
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

        _ = Expect.FailedReason(TestHost.Drawn(picture, new FrameTextures(input, output, [])).RunSafe(), reason);

        Assert.Equal(sentinel, TextureSamples.Read(output));
        _ = TestHost.Drawn(TextureSamples.Pass(Samples(target, 1f), target), new FrameTextures(input, output, [])).Run();
        Assert.Equal(Samples(target, 1f), TextureSamples.Read(output));
    }

    // --- [EFFECTS]

    [Fact]
    public async Task APictureFormedForADisplayComesBackEncodedForItAndAnExposedOneStaysAsItWas() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelContent.Colors light = new(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb));
        PixelFrame scene = PixelFrame.Row([new(0.25f, 0.25f, 0.25f, 1f)], light).ThrowIfFail();

        PixelFrame formed = await scene.With(TestHost.Renderer, new ImageFormation(ToneMapping.PbrNeutral)).RunAsync(token);
        PixelFrame exposed = await scene.With(TestHost.Renderer, new SceneExposure(1f)).RunAsync(token);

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
        Picture source = TextureSamples.Pass([.. Enumerable.Repeat(new Vector4(light, 1f), extent.Width * extent.Height)], extent);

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
    private static readonly PixelExtent s_extent = PixelExtent.Validated(1, 1).ThrowIfFail();

    [Fact(Timeout = 15000)]
    public async Task ClosingARendererEndsNeitherItsOwnUnfinishedWorkNorThatOfAnother() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTLTexture pending = TextureSamples.Texture(host.Device, s_extent, [new(0.25f, 0.5f, 0.75f, 1f)]);
        using IMTLTexture input = TextureSamples.Texture(host.Device, s_extent, [Vector4.Zero]);
        using IMTLTexture closing = TextureSamples.Texture(host.Device, s_extent, [Vector4.Zero]);
        using IMTLTexture staying = TextureSamples.Texture(host.Device, s_extent, [Vector4.Zero]);
        using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using MetalRenderer closed = await MetalRenderer.For(host.Device).RunAsync(token);
        using MetalRenderer open = await closed.With(pace: WorkPace.Frame).RunAsync(token);
        using IMTLCommandBuffer held = TestHost.Held(gate, pending, input);
        try {
            using Submission submitted = await closed.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, closing, [])).RunAsync(token);

            closed.Dispose();

            Fin<Submission> refused = await Expect.RunSafeAsync(closed.Submit(new Picture.Frame(), new FrameTextures(input, closing, [])));
            using Submission kept = await open.Submit(new Picture.Frame().Exposed(2f), new FrameTextures(input, staying, [])).RunAsync(token);
            Assert.Equal(Vector4.Zero, Assert.Single(TextureSamples.Read(closing)));
            gate.SignaledValue = 1;
            _ = await submitted.Completed.RunAsync(token);
            _ = await kept.Completed.RunAsync(token);
            Assert.True(refused.RequireFailure().HasException<ObjectDisposedException>());
        } finally {
            gate.SignaledValue = 1;
        }

        Assert.Equal(new Vector4(0.5f, 1f, 1.5f, 1f), Assert.Single(TextureSamples.Read(closing)));
        Assert.Equal(new Vector4(1f, 2f, 3f, 1f), Assert.Single(TextureSamples.Read(staying)));
    }

    // --- [CONTENT]

    [Theory(Timeout = 15000)]
    [InlineData(false, 0.875f, 0.25f, 0.625f)]
    [InlineData(true, 0.625f, 0.375f, 0.375f)]
    public async Task APictureOfATextureIsKeptWhileItsLeaseStatesTheSameContent(bool guided, float red, float green, float blue) {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTLTexture input = TextureSamples.Texture(host.Device, s_extent, [new(0.25f, 0.5f, 0f, 1f)]);
        using IMTLTexture guide = TextureSamples.Texture(host.Device, s_extent, [new(0.75f, 0.25f, 0.5f, 1f)]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, s_extent, [Vector4.Zero]);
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
