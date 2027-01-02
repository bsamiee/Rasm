using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Reconstruction;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostCommandsTests(TestHost host) {
    [Fact]
    public void AMissingInterfaceCanLoadLaterAndStaysAvailable() {
        int attempts = 0;
        SchedulingInterface native = new(host.Device, () => ++attempts is 1 ? throw new DllNotFoundException() : scheduling_status.done);

        _ = Expect.FailedReason(Read(), MetalReason.Missing);
        Assert.Equal(2, Read().ThrowIfFail());
        Assert.Equal(2, Read().ThrowIfFail());

        Fin<int> Read() => native.Run(() => Fin.Succ(attempts));
    }

    [Fact(Timeout = 15000)]
    public async Task AStepNobodyPreparedIsRefusedAndItsHostCommitsTheBufferAllTheSame() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Picture source = new Picture.Frame();
        Picture picture = Range(0, 5).Fold(source, static (held, _) => held.Exposed(1f));
        using IMTLTexture input = host.Texture(PixelExtent.Single, new(0.25f, 0.5f, 1f, 1f));
        using IMTLTexture output = host.Texture(PixelExtent.Single, Vector4.UnitW);
        FrameTextures frame = new(input, output, []);
        using IMTLCommandBuffer unprepared = TestHost.CommandBuffer();
        using IMTLCommandBuffer prepared = TestHost.CommandBuffer();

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

    private static IO<Unit> Ended(IMTLCommandBuffer commands) => use(Submission.Of(commands)).Bind(static submission => submission.Completed).Bracket();

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AFrameGoesOnFromTheLastWhereItsHostCommittedThat(bool committed) {
        using TemporalHistory history = new();
        using IMTLCommandBuffer first = TestHost.CommandBuffer();
        using IMTLCommandBuffer second = TestHost.CommandBuffer();

        Assert.False(Continues(first));
        _ = when(committed, IO.lift(first.Commit)).As().Run();

        Assert.Equal(committed, Continues(second));

        bool Continues(IMTLCommandBuffer commands) {
            TemporalFrame frame = history.Begin(1, reset: false, Some(commands)).ThrowIfFail();
            (IDisposable state, bool continues) = frame.Step(history, static () => Fin.Succ(new StepClock())).ThrowIfFail();
            using (state)
                return continues;
        }
    }
}
