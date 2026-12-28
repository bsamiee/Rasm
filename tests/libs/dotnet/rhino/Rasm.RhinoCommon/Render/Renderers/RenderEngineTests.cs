using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Renderers;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderEngineTests(Fixtures fixtures) {
    private sealed class Probe : IDefined<RenderEngine> {
        public static RenderEngine Definition { get; } = new(new LocalizeStringPair(nameof(Probe), nameof(Probe)), TimeProvider.System,
            static _ => IO.pure(new RenderWork(static _ => IO.pure(Some(1d))))) { Viewport = new ViewportMode(Guid.NewGuid()) };
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task AChannelPlanFillsOnlyDeclaredRequestsAndLeavesHostWireframesToTheHost(bool hostWires)
        => RhinoHost.RunAsync(IO.lift(() => {
            Guid color = RenderWindow.ChannelId(RenderWindow.StandardChannels.RGBA);
            Guid depth = RenderWindow.ChannelId(RenderWindow.StandardChannels.DistanceFromCamera);
            Guid normal = RenderWindow.ChannelId(RenderWindow.StandardChannels.NormalXYZ);
            Guid wires = RenderWindow.ChannelId(RenderWindow.StandardChannels.WireframeCurvesRGBA);
            (Seq<RenderChannel> filled, Seq<Guid> unfilled) = EngineStart.Assigned(
                [new RenderChannel.Standard(RenderWindow.StandardChannels.DistanceFromCamera)], toHashSet(Seq(color, depth, normal, wires)), None, hostWires);

            Assert.Equal(toHashSet(Seq(color, depth)), toHashSet(filled.Map(static channel => channel.Id)));
            Assert.Equal(hostWires ? toHashSet(Seq(normal)) : toHashSet(Seq(normal, wires)), toHashSet(unfilled));
            Assert.Contains(RenderWindow.ChannelId(RenderWindow.StandardChannels.Red), filled.Bind(static channel => channel.Ids));
        }).OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task StoppingACaptureKeepsTheLiveViewportRendererRegistered() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(64, 48);
        ViewportRenderer<Probe> live = new();
        ViewportRenderer<Probe> capture = new();

        Option<RenderProgress> found = await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(RenderEngineTests), DefinedViewportProjection.Perspective, size)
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
            from held in ViewportRender.In(doc, port.Id)
            from progress in held.Traverse(static render => render.Progress).As()
            select progress));

        Assert.False(Assert.Single(found.ToSeq()).ForCapture);
    }
}
