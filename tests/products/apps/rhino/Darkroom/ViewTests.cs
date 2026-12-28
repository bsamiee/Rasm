using System.Globalization;
using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Pictures;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Masks;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Storage.Records;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ViewTests(Fixtures fixtures) {
    private static SessionView Views => new(new Stage(SKRect.Create(900, 700), 1f), PanelState.Docked, PanelInterface.Views, Hidden: false);

    [Fact]
    public async Task TheEightiethViewCanMoveToTheFrontWithoutLosingTheSelectedShot() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<QueuedRender> shots = toSeq(Enumerable.Range(1, 80)).Map(static n =>
            QueuedRender.Of(new RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"View {n}")))).Strict();
        QueuedRender selected = shots[79];
        Workspace room = Studio.Room(doc) with {
            Queue = ViewList.Empty with { Entries = shots },
            View = new WorkspaceView { Entry = Some(selected.Id) },
        };

        Seq<QueuedRender> rows = Assert.Single(ViewRows.Entries.Member.Read(room).ToSeq());
        Workspace moved = ViewRows.Entries.Member.Written(room, selected.Cons(rows.Take(79))).ThrowIfFail();

        Assert.Equal(Some(selected), moved.Chosen);
        Assert.Equal(selected.Cons(shots.Take(79)), moved.Queue.Entries);
    }

    // --- [STRIPS]

    [Fact]
    public async Task TheEmptyViewsPageKeepsItsStripUntilThePanelHidesOrClosesOrAnotherPageOpens() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Workspace room = Studio.Room(doc);
        SessionView views = Views with { Stage = new Stage(SKRect.Create(539, 366), 1f), Panel = PanelState.Collapsed };

        Assert.IsType<StripContent.Views>(Assert.Single(room.Strip(views).ToSeq()));
        Assert.All(Seq(
            views with { Stage = new Stage(SKRect.Create(539, 1), 1f) },
            views with { Hidden = true },
            views with { Panel = PanelState.Closed },
            views with { Tool = PanelInterface.Picture },
            views with { Tool = PanelInterface.Files }), other => Assert.True(room.Strip(other).IsNone));
    }

    [Fact]
    public async Task BrowsingLooksTakesPriorityOverTheRunTimelineAndItsResultsHideBoth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = Studio.Shot("Pool");
        Instant at = Instant.FromUnixTimeSeconds(60);
        Workspace room = Studio.Room(doc) with { Queue = ViewList.Empty.Added(shot) };
        Workspace rendering = room with { Run = room.Run with { Work = Some(Studio.Run((shot, new JobState.Rendering(new WorkerId("studio", 1, at)), 0))) } };
        Workspace sheet = rendering with { View = new WorkspaceView { Tool = Some<PictureTool>(new PictureTool.Sheet(Some(shot.Id))) } };
        Workspace results = room with { Run = room.Run with { Work = Some(Studio.Run((shot, new JobState.Finished(at), 1))) } };

        Assert.IsType<StripContent.Run>(Assert.Single(rendering.Strip(Views).ToSeq()));
        Assert.Equal(Some<StripContent>(new StripContent.Bands(new StripSource.Looks())), sheet.Strip(Views));
        Assert.True(results.Strip(Views).IsNone);
        Assert.True(Overlays.Sheet.Shown(results, Views));
        Assert.False(Overlays.Sheet.Shown(results, Views with { Panel = PanelState.Closed }));
    }

    // --- [MARKS]

    [Fact]
    public async Task OnlyTheViewsPageHatchesOwnersOfMissingAssetsAndIgnoresOtherRefusals() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<Guid> owners = [Guid.NewGuid(), Guid.NewGuid()];
        RenderFinding texture = new(CheckGrade.Caution, Fault.Of(RhinoReason.Missing, "Stone.png")) { Asset = Some("Stone.png"), Owner = Some("Limestone"), Objects = owners };
        RenderFinding other = new(CheckGrade.Refusal, Fault.Of(RhinoReason.Unwritable, Guid.NewGuid())) { Objects = [Guid.NewGuid()] };
        Workspace Checked(params Seq<RenderFinding> found) => Studio.Room(doc) with { Run = new RunReading(None, new RenderFindings(found), []) };
        Workspace blocked = Checked(other, texture);

        PictureKind.Isolated marked = Assert.IsType<PictureKind.Isolated>(blocked.Shown(Views));

        Assert.True(marked.Hatch.IsSome);
        Assert.False(marked.DimOutside);
        Assert.Equal(toHashSet(owners), toHashSet(Assert.IsType<CoverageSource.Objects>(Assert.Single(marked.Mask.Layers).Source).Ids));
        Assert.IsType<PictureKind.Graded>(blocked.Shown(Views with { Tool = PanelInterface.Picture }));
        Assert.IsType<PictureKind.Graded>(blocked.Shown(Views with { Hidden = true }));
        Assert.IsType<PictureKind.Graded>(Checked(other).Shown(Views));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TheKeyPlanPlacesEachCameraInItsOwnFieldAndIsReadOnce() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        RenderView.Named left = new("West");
        QueuedRender west = QueuedRender.Of(left);
        QueuedRender east = QueuedRender.Of(new RenderView.Active());
        Workspace room = Studio.Room(doc) with { Queue = ViewList.Empty.Added(west, east) };

        ((double low, double high, double near) frustum, KeyPlanSnapshot plan, Option<KeyPlanSnapshot> held) = await RhinoHost.RunAsync((
            from bounds in IO.lift(() => {
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 3));
                RhinoViewport viewport = Assert.IsType<RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewport;
                _ = viewport.ChangeToPerspectiveProjection(symmetricFrustum: true, lensLength: 50d);
                viewport.SetCameraLocations(Point3d.Origin, new Point3d(-20, -10, 5));
                _ = doc.NamedViews.Add(left.View, viewport.Id);
                viewport.SetCameraLocations(Point3d.Origin, new Point3d(20, -10, 5));
                Assert.True(viewport.GetFrustum(out double low, out double high, out _, out _, out double near, out _));
                return (low, high, near);
            })
            from read in KeyPlanSnapshot.Read(room, KeyPlanSnapshot.RequestOf(room))
            select (bounds, read, KeyPlanSnapshot.Held(room))).OnMainThread);

        CameraView overhead = Assert.Single(plan.Overhead.ToSeq());
        CameraView live = Assert.Single(plan.Cameras, camera => camera.Key == PanelInterface.KeyOf(east.Id)).Camera;
        Assert.True(Across(Assert.Single(plan.Cameras, camera => camera.Key == PanelInterface.KeyOf(west.Id)).Camera) < Across(live));
        Assert.Equal(Some(plan), held);
        Assert.Equal(double.Atan2(frustum.high, frustum.near) - double.Atan2(frustum.low, frustum.near), Assert.Single(new CameraMeasure.FieldOfView(CameraMeasureAxis.Horizontal).Of(live).ToSeq()), 1e-5);

        double Across(CameraView camera) => overhead.Project(camera.Frame.Origin).ThrowIfFail().Normalized.X;
    }
}
