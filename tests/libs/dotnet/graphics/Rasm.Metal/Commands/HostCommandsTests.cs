using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostCommandsTests(TestHost host) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(1, 1).ThrowIfFail();

    private static IMTLCommandBuffer Opened() => Assert.IsType<IMTLCommandBuffer>(TestHost.Renderer.Queue.CommandBuffer(), exactMatch: false);

    private static IO<Unit> Ended(IMTLCommandBuffer commands) => use(Submission.Of(commands)).Bind(static submission => submission.Completed).Bracket();

    [Fact(Timeout = 15000)]
    public async Task AStepNobodyPreparedIsRefusedAndItsHostCommitsTheBufferAllTheSame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Picture picture = toSeq(Range(0, 5)).Fold<Picture>(new Picture.Frame(), static (held, _) => held.Exposed(1f));
        using IMTLTexture input = TextureSamples.Texture(host.Device, s_extent, [new(0.25f, 0.5f, 1f, 1f)]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, s_extent, [Vector4.UnitW]);
        FrameTextures frame = new(input, output, []);
        using IMTLCommandBuffer unprepared = Opened();
        using IMTLCommandBuffer prepared = Opened();

        Fin<Unit> refused = TestHost.Renderer.Encode(picture, frame, unprepared);
        _ = await Ended(unprepared).RunAsync(token);
        Vector4 kept = Assert.Single(TextureSamples.Read(output));
        _ = await TestHost.Renderer.Prepare(picture, frame).RunAsync(token);
        _ = TestHost.Renderer.Encode(picture, frame, prepared).ThrowIfFail();
        _ = await Ended(prepared).RunAsync(token);

        _ = Expect.FailedReason(refused, MetalReason.Unsupported);
        Assert.Equal(Vector4.UnitW, kept);
        Assert.Equal(new Vector4(8f, 16f, 32f, 1f), Assert.Single(TextureSamples.Read(output)));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AFrameGoesOnFromTheLastWhereItsHostCommittedThat(bool committed) {
        using TemporalHistory history = new();
        using IMTLCommandBuffer first = Opened();
        using IMTLCommandBuffer second = Opened();

        _ = Continues(first);
        _ = when(committed, IO.lift(first.Commit)).As().Run();

        Assert.Equal(committed, Continues(second));

        bool Continues(IMTLCommandBuffer commands) => history.Begin(1, reset: false, Some(commands)).ThrowIfFail().Continues;
    }

    [Fact(Timeout = 15000)]
    public async Task AFrameOfAMetal4QueueRunsBetweenWhatTheQueueHoldsAndWhatFollows() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTL4CommandQueue queue = Assert.IsType<IMTL4CommandQueue>(host.Device.CreateMTL4CommandQueue(), exactMatch: false);
        using IMTLSharedEvent before = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLSharedEvent after = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLTexture input = TextureSamples.Texture(host.Device, s_extent, [Vector4.UnitW]);
        using IMTLTexture output = TextureSamples.Texture(host.Device, s_extent, [Vector4.Zero]);
        queue.WaitForEvent(before, 1);
        try {
            using Submission submission = await TestHost.Renderer.Submit(new Picture.Frame().Exposed(1f), new FrameTextures(input, output, []) { Queue = Some(queue) }).RunAsync(token);
            queue.SignalEvent(after, 1);
            _ = TexturePool.Written(input, PixelFrame.Row([new(0.25f, 0.5f, 1f, 1f)], new PixelContent.Colors(AlphaConvention.Associated)).ThrowIfFail()).ThrowIfFail();
            before.SignaledValue = 1;

            Assert.True(await Task.Run(() => after.WaitUntilSignaledValue(1, 10000), token));
        } finally {
            before.SignaledValue = 1;
        }

        Assert.Equal(new Vector4(0.5f, 1f, 2f, 1f), Assert.Single(TextureSamples.Read(output)));
    }
}
