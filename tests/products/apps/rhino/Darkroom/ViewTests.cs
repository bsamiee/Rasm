using System.Globalization;
using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.Imaging.Masks;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ViewTests(Fixtures fixtures) {
    [Fact]
    public async Task TheEightiethViewCanMoveToTheFrontWithoutLosingTheSelectedShot() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<QueuedRender> shots = toSeq(Enumerable.Range(1, 80)).Map(static n =>
            QueuedRender.Of(new RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"View {n}")))).Strict();
        QueuedRender selected = shots[79];
        Workspace workspace = Studio.Room(doc) with {
            Queue = ViewList.Empty with { Entries = shots },
            View = new WorkspaceView { Entry = Some(selected.Id) },
        };
        Seq<QueuedRender> rows = Assert.Single(ViewRows.Entries.Member.Read(workspace).ToSeq());
        Workspace moved = ViewRows.Entries.Member.Written(workspace, selected.Cons(rows.Take(79))).ThrowIfFail();

        Assert.Equal(selected, Assert.Single(moved.Chosen.ToSeq()));
        Assert.Equal(selected.Cons(shots.Take(79)), moved.Queue.Entries);
    }

    [Fact]
    public async Task TheEmptyViewsPageKeepsItsStripUntilThePanelHidesOrClosesOrAnotherPageOpens() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Workspace workspace = Studio.Room(doc);
        SessionView views = new(new Stage(SKRect.Create(539, 366), 1f), PanelState.Collapsed, PanelInterface.Views, Hidden: false);

        Assert.IsType<StripContent.Views>(Assert.Single(workspace.Strip(views).ToSeq()));
        Assert.True(workspace.Strip(views with { Stage = new Stage(SKRect.Create(539, 1), 1f) }).IsNone);
        Assert.True(workspace.Strip(views with { Hidden = true }).IsNone);
        Assert.True(workspace.Strip(views with { Panel = PanelState.Closed }).IsNone);
        Assert.True(workspace.Strip(views with { Tool = PanelInterface.Picture }).IsNone);
        Assert.True(workspace.Strip(views with { Tool = PanelInterface.Files }).IsNone);
    }

    [Fact]
    public async Task BrowsingLooksTakesPriorityOverTheRunTimelineAndItsResultsHideBoth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        Workspace workspace = Studio.Room(doc);
        SessionView views = new(new Stage(SKRect.Create(900, 700), 1f), PanelState.Docked, PanelInterface.Views, Hidden: false);
        RunReading run = workspace.Run with { Work = Some(Studio.Run((shot, Studio.Rendering, 0))) };
        Workspace rendering = workspace with { Queue = workspace.Queue.Added(shot), Run = run };
        Workspace sheet = rendering with { View = new WorkspaceView { Sheet = new SheetState.Compare(None, Some(shot.Id)) } };
        Workspace results = rendering with { Run = run with { Work = Some(Studio.Run((shot, new JobState.Finished(Instant.FromUnixTimeSeconds(60)), 1))) } };

        Assert.IsType<StripContent.Run>(Assert.Single(rendering.Strip(views).ToSeq()));
        Assert.IsType<StripContent.Looks>(Assert.Single(sheet.Strip(views).ToSeq()));
        Assert.True(results.Strip(views).IsNone);
        Assert.True(Overlays.Sheet.Shown(results, views));
        Assert.False(Overlays.Sheet.Shown(results, views with { Panel = PanelState.Closed }));
    }

    [Fact]
    public async Task OnlyTheViewsPageHatchesOwnersOfMissingAssetsAndIgnoresOtherRefusals() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Workspace workspace = Studio.Room(doc);
        Guid wall = Guid.NewGuid();
        Guid floor = Guid.NewGuid();
        RenderFinding texture = new(CheckGrade.Caution, Fault.Of(RhinoReason.Missing, "Stone.png")) {
            Asset = Some("Stone.png"), Owner = Some("Limestone"), Objects = [wall, floor],
        };
        RenderFinding other = new(CheckGrade.Refusal, Fault.Of(RhinoReason.Unwritable, Guid.NewGuid())) { Objects = [Guid.NewGuid()] };
        Workspace blocked = workspace with { Run = workspace.Run with { Findings = new RenderFindings([other, texture]) } };
        SessionView views = new(new Stage(SKRect.Create(900, 700), 1f), PanelState.Docked, PanelInterface.Views, Hidden: false);

        PictureKind.Isolated marked = Assert.IsType<PictureKind.Isolated>(blocked.Shown(views));

        Assert.True(marked.Hatch.IsSome);
        Assert.False(marked.DimOutside);
        Assert.Equal(toHashSet(Seq(wall, floor)), toHashSet(Assert.IsType<CoverageSource.Objects>(Assert.Single(marked.Mask.Layers).Source).Ids));
        Assert.IsType<PictureKind.Graded>(blocked.Shown(views with { Tool = PanelInterface.Picture }));
        Assert.IsType<PictureKind.Graded>(blocked.Shown(views with { Hidden = true }));
        Assert.IsType<PictureKind.Graded>((workspace with { Run = workspace.Run with { Findings = new RenderFindings([other]) } }).Shown(views));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TheKeyPlanProjectsPerspectiveWedgesAndParallelFields() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        RenderView.Named left = new("West");
        QueuedRender west = QueuedRender.Of(left);
        QueuedRender east = QueuedRender.Of(new RenderView.Active());
        ViewList queue = ViewList.Empty.Added(west, east);
        ((double low, double high, double near) frustum, KeyPlanSnapshot map, Option<KeyPlanSnapshot> held) = await RhinoHost.RunAsync((
            from bounds in IO.lift(() => {
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 3));
                RhinoView active = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false);
                RhinoViewport viewport = active.ActiveViewport;
                _ = viewport.ChangeToPerspectiveProjection(symmetricFrustum: true, lensLength: 50d);
                viewport.SetCameraLocations(Point3d.Origin, new Point3d(-20, -10, 5));
                _ = doc.NamedViews.Add(left.View, viewport.Id);
                viewport.SetCameraLocations(Point3d.Origin, new Point3d(20, -10, 5));
                Assert.True(viewport.GetFrustum(out double low, out double high, out _, out _, out double near, out _));
                return (low, high, near);
            })
            let workspace = Studio.Room(doc) with { Queue = queue }
            from plan in KeyPlanSnapshot.Read(workspace, KeyPlanSnapshot.KeyOf(workspace))
            select (bounds, plan, KeyPlanSnapshot.Held(workspace))).OnMainThread);

        KeyPlanCamera chosen = Assert.Single(map.Cameras, camera => camera.Entry == west.Id);
        KeyPlanCamera live = Assert.Single(map.Cameras, camera => camera.Entry == east.Id);
        Assert.True(chosen.Placed.Position.X < live.Placed.Position.X);
        Assert.Contains(chosen.Placed.Position, chosen.Placed.Field);
        Assert.Contains(live.Placed.Position, live.Placed.Field);
        Assert.Equal(Some(map), held);
        Assert.Equal(double.Atan2(frustum.high, frustum.near) - double.Atan2(frustum.low, frustum.near), Assert.Single(live.Camera.HorizontalFieldOfView.ToSeq()), 1e-5);

        Plane frame = new(Point3d.Origin, Vector3d.YAxis, Vector3d.ZAxis);
        Point3d target = new(-10d, 0d, 0d);
        CameraView shifted = live.Camera with {
            Pose = new CameraPose(frame, target, live.Camera.Pose.Lens),
            Window = new FrustumWindow(-1d, 4d, -2d, 1d, 1d, 50d),
        };
        Seq<Point2d> wedge = shifted.Footprint(Plane.WorldXY, new Interval(0d, shifted.TargetDepth)).ThrowIfFail();
        Assert.Equal(3, wedge.Count);
        Assert.Contains(new Point2d(-10d, -10d), wedge);
        Assert.Contains(new Point2d(-10d, 40d), wedge);

        CameraView parallel = shifted with { Pose = shifted.Pose with { Lens = new CameraLens.Parallel(1.5d) } };
        Seq<Point2d> field = parallel.Footprint(Plane.WorldXY, new Interval(0d, parallel.TargetDepth)).ThrowIfFail();
        Assert.Equal(4, field.Count);
        Assert.Contains(new Point2d(0d, -1d), field);
        Assert.Contains(new Point2d(0d, 4d), field);
        Assert.Contains(new Point2d(-10d, -1d), field);
        Assert.Contains(new Point2d(-10d, 4d), field);
    }
}
