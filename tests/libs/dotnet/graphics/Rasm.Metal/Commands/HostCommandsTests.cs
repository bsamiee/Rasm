using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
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

    [Fact(Timeout = 15000)]
    public async Task ARunWritesIntoATextureOfItsHostAndReachesItsSignal() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using IMTLTexture output = TextureSamples.Texture(host.Device, s_extent, [Vector4.UnitW]);
        using IMTLSharedEvent ended = Assert.IsType<IMTLSharedEvent>(host.Device.CreateSharedEvent(), exactMatch: false);
        using IMTLCommandBuffer commands = Opened();
        KernelRun run = new(KernelRecord.Kernel(ShaderFunction.ImagingPresentCopy) with { Reads = [TextureSamples.Pass([new(0.25f, 0.5f, 1f, 1f)], s_extent)] },
            new KernelOutput.Updated(new KernelVolume.Held(TextureLease.Lent(output)))) { Grid = KernelGrid.Threads(1) };

        _ = await TestHost.Renderer.Prepare(run).RunAsync(token);
        Vector4 rehearsed = Assert.Single(TextureSamples.Read(output));
        _ = TestHost.Renderer.Encode(run, commands, new FrameOrder { Signals = [(ended, 1UL)] }).ThrowIfFail();
        _ = await Ended(commands).RunAsync(token);

        Assert.Equal(Vector4.UnitW, rehearsed);
        Assert.Equal(new Vector4(0.25f, 0.5f, 1f, 1f), Assert.Single(TextureSamples.Read(output)));
        Assert.Equal(1UL, ended.SignaledValue);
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
}
