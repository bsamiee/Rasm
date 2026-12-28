using System.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RealtimeTests(Fixtures fixtures) {
    private sealed class Probe : RealtimeEngine<Probe>, IDefined<RealtimeDefinition> {
        public static RealtimeDefinition Definition { get; } = new(nameof(Probe), TimeProvider.System);

        protected override IO<RealtimeWork> Start(RealtimeStart start) => IO.pure(new RealtimeWork(unitIO));
    }

    [Fact]
    public Task PausingTwiceAndResumingTwiceExcludesTheEntirePauseExactlyOnce()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Size size = new(3, 2);
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            Instant start = Instant.FromUnixTimeSeconds(0);
            RealtimeSession session = new(new RealtimeTarget(size, ForCapture: true, window), start, 3, Some(4));
            RealtimeSession running = session
                .With(new RealtimeControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(2))
                .With(new RealtimeControl.Pause(Paused: true), Instant.FromUnixTimeSeconds(5))
                .With(new RealtimeControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(11))
                .With(new RealtimeControl.Pause(Paused: false), Instant.FromUnixTimeSeconds(15));

            Assert.Equal(NodaTime.Duration.FromSeconds(6), Instant.FromUnixTimeSeconds(15) - running.Started);
            Assert.True(running.PausedAt.IsNone);
        }).OnMainThread);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task APassLimitCannotFinishALockedOrEmptyFrameAndOnlyACaptureCanFinishWithoutALimit(bool capture)
        => RhinoHost.RunAsync(IO.lift(() => {
            Size size = new(3, 2);
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            Instant at = Instant.FromUnixTimeSeconds(0);
            RealtimeSession empty = new(new RealtimeTarget(size, capture, window), at, 5, Some(4));
            RealtimeSession locked = (empty with { Frame = Some(1u) }).With(new RealtimeControl.Lock(Locked: true), at);
            RealtimeSession finished = locked.With(new RealtimeControl.Lock(Locked: false), at);

            Assert.False(empty.Completed);
            Assert.False(locked.Completed);
            Assert.True(finished.Completed);
            Assert.Equal(Some(1d), finished.Progress);
            Assert.False(finished.With(new RealtimeControl.Limit(Some(6)), at).Completed);
            Assert.Equal(capture, finished.With(new RealtimeControl.Limit(None), at).Completed);
        }).OnMainThread);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task ConvergenceFinishesAnyUnlockedFrameWithoutALimitAndReadsAsFullProgress(bool capture)
        => RhinoHost.RunAsync(IO.lift(() => {
            Size size = new(3, 2);
            using RenderWindow window = Assert.IsType<RenderWindow>(RenderWindow.Create(size));
            Instant at = Instant.FromUnixTimeSeconds(0);
            RealtimeSession open = new(new RealtimeTarget(size, capture, window), at, 2, None);
            RealtimeSession converged = open with { Frame = Some(1u), Converged = true };

            Assert.False((open with { Converged = true }).Completed);
            Assert.True(converged.Completed);
            Assert.True((converged with { Limit = Some(9) }).Completed);
            Assert.Equal(Some(1d), converged.Progress);
            Assert.False(converged.With(new RealtimeControl.Lock(Locked: true), at).Completed);
        }).OnMainThread);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task AChannelPlanFillsOnlyDeclaredRequestsAndLeavesHostWireframesToTheHost(bool hostWires)
        => RhinoHost.RunAsync(IO.lift(() => {
            Guid color = RenderWindow.ChannelId(RenderWindow.StandardChannels.RGBA);
            Guid depth = RenderWindow.ChannelId(RenderWindow.StandardChannels.DistanceFromCamera);
            Guid normal = RenderWindow.ChannelId(RenderWindow.StandardChannels.NormalXYZ);
            Guid wires = RenderWindow.ChannelId(RenderWindow.StandardChannels.WireframeCurvesRGBA);
            ChannelPlan plan = ChannelPlan.Of(
                [new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera)], toHashSet(Seq(color, depth, normal, wires)), None, hostWires);

            Assert.Equal(toHashSet(Seq(color, depth)), toHashSet(plan.Filled.Map(static channel => channel.Id)));
            Assert.Equal(hostWires ? toHashSet(Seq(normal)) : toHashSet(Seq(normal, wires)), toHashSet(plan.Unfilled));
            Assert.True(plan.Fills(RenderWindow.ChannelId(RenderWindow.StandardChannels.Red)));
            Assert.False(plan.Fills(normal));
        }).OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task StoppingACaptureKeepsTheLiveViewportRendererRegistered() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(64, 48);
        Probe live = new();
        Probe capture = new();
        Option<Probe> found = await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(RealtimeTests), DefinedViewportProjection.Perspective, size)
            let port = view.ActiveViewport
            from info in use(() => new ViewInfo(port))
            from camera in use(() => new ViewportInfo(port))
            from shown in use(() => Assert.IsType<RenderWindow>(RenderWindow.Create(size)))
            from captured in use(() => Assert.IsType<RenderWindow>(RenderWindow.Create(size)))
            from started in Calls.Accepted(() => live.StartRenderer(size.Width, size.Height, doc, info, camera, forCapture: false, shown))
            from cleanup in Scopes.Released(live.ShutdownRenderer)
            from copied in Calls.Accepted(() => capture.StartRenderer(size.Width, size.Height, doc, info, camera, forCapture: true, captured))
            from ended in IO.lift(capture.ShutdownRenderer)
            from stopped in IO.lift(() => Assert.False(capture.IsRendererStarted()))
            from held in RealtimeEngine.In<Probe>(doc, new ViewportTarget.Id(port.Id))
            select held));
        Assert.Same(live, Assert.Single(found.ToSeq()));
    }
}
