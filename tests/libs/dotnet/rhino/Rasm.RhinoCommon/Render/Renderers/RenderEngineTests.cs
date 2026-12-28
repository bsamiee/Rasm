using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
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
        public static RenderEngine Definition { get; } = Engine(static _ => IO.pure<PassOutcome>(new PassOutcome.Converged())) with { Viewport = new ViewportMode(Guid.NewGuid()) };
    }

    private static RenderEngine Engine(Func<RenderPass, IO<PassOutcome>> pass)
        => new(new LocalizeStringPair(nameof(Probe), nameof(Probe)), [], TimeProvider.System, _ => IO.pure(new RenderWork(pass) { Area = new Size(100, 100) }));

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
    public Task DroppingADraggedWallMovesNothingThoughItsMeshAndPoseBothChange()
        => RhinoHost.RunAsync(
            (from rest in use(static () => Assert.IsType<Mesh>(Mesh.CreateFromBox(new BoundingBox(new Point3d(0d, 0d, 0d), new Point3d(4d, 0.2d, 3d)), 4, 1, 3)))
             from dropped in use(() => rest.DuplicateMesh())
             from bent in use(() => rest.DuplicateMesh())
             from asserted in IO.lift(() => {
                 const uint Wall = 1u;
                 Transform drag = Transform.Translation(5d, 1d, 0d) * Transform.Rotation(0.3d, Vector3d.ZAxis, Point3d.Origin);
                 Assert.True(dropped.Transform(drag));
                 bent.Vertices.SetVertex(0, new Point3d(-1d, 0d, 0d));
                 Guid id = Guid.NewGuid();
                 SceneChanges Shaped(Mesh mesh) => new() {
                     Meshes = HashMap((id, Some(new SceneMesh(mesh, [], Transform.Identity, None, None) { Landmarks = MeshLandmarks.Of(mesh) }))),
                     Instances = HashMap((Wall, Some(new SceneInstance(id, 0u, Transform.Identity, id, Layer: 0)))),
                 };
                 SceneMotion dragged = SceneMotion.Of(Shaped(rest)).After(new SceneChanges { Transforms = HashMap((Wall, drag)) }).Drawn;

                 Transform before = Assert.Single(dragged.After(Shaped(dropped)).Motions[Wall].Before.ToSeq());
                 Assert.All(dropped.Vertices.ToPoint3dArray(), point => Assert.True((before * point).DistanceTo(point) < 1e-4d, $"{point}"));
                 Assert.True(dragged.After(Shaped(bent)).Motions[Wall].Before.IsNone);
             })
             select unit).Bracket());

    [Fact(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task StoppingEndsARenderBetweenTwoAreasOfAPass() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(1_600, 900);
        Atom<int> drawn = Atom(0);
        TaskCompletionSource second = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Atom<Option<Fin<Unit>>> ended = Atom(Option<Fin<Unit>>.None);
        RenderEngine engine = Engine(_ => drawn.SwapIO(static count => count + 1).Bind(count => count is 2
            ? IO.liftAsync(async environment => {
                second.SetResult();
                await Task.Delay(Timeout.Infinite, environment.Token);
                return (PassOutcome)new PassOutcome.Refined();
            })
            : IO.pure<PassOutcome>(new PassOutcome.Refined())));
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(doc, nameof(RenderEngineTests), DefinedViewportProjection.Perspective, size)
            from info in use(() => new ViewInfo(view.ActiveViewport))
            from window in use(() => Assert.IsType<RenderWindow>(RenderWindow.Create(size)))
            from camera in new CameraSource.Port(new ViewportTarget.Id(view.ActiveViewportID)).Read(doc)
            from sized in IO.lift(camera.Sized(size))
            from stopped in RenderLoop.Started(new RenderOpening(engine, doc, new RenderTarget.Window(new RenderStart.Full(), Preview: false), window, info, sized) {
                Shown = static _ => unitIO,
                Ended = outcome => ended.SwapIO(_ => Some(outcome)).Map(unit),
            }).Bind(_ => IO.liftAsync(() => second.Task.WaitAsync(TestContext.Current.CancellationToken).ToUnit())).Bracket()
            select unit));
        Assert.Equal(2, drawn.Value);
        Assert.True(ended.Value.Exists(static outcome => outcome.IsFail));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task StoppingACaptureKeepsTheLiveViewportRendererRegistered() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(64, 48);
        ViewportRenderer<Probe> live = new();
        ViewportRenderer<Probe> capture = new();
        Option<ViewportRender> found = await RhinoHost.RunAsync(RhinoHost.Native(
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
            from held in ViewportRender.In(doc, new ViewportTarget.Id(port.Id))
            select held));
        Assert.Equal(Probe.Definition.Viewport.Map(static mode => mode.Id), found.Map(static render => render.Mode));
    }
}
