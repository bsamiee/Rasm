using System.Globalization;
using Darkroom.Interface;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

public sealed class ViewTests(Fixtures fixtures) {
    [Fact]
    public async Task TheEightiethViewCanMoveToTheFrontWithoutLosingTheSelectedShotOrTheOtherPages() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<QueuedRender> shots = toSeq(Enumerable.Range(1, 80)).Map(static n =>
            QueuedRender.Of(new RenderView.Named(string.Create(CultureInfo.InvariantCulture, $"View {n}")))).Strict();
        QueuedRender selected = shots[79];
        DarkroomState room = Studio.Room(doc) with {
            Queue = RenderQueue.Empty with { Entries = shots },
            View = new DarkroomView { Entry = Some(selected.Id) },
        };
        Seq<QueuedRender> rows = Assert.Single(ViewRows.Entries.Member.Read(room).ToSeq());
        DarkroomState moved = ViewRows.Entries.Member.Written(room, selected.Cons(rows.Take(79))).ThrowIfFail();

        Assert.Equal(selected, Assert.Single(moved.Chosen.ToSeq()));
        Assert.Equal(selected.Cons(shots.Take(79)), moved.Queue.Entries);
    }

    [Fact]
    public async Task TheEmptyViewsPageKeepsItsStripUntilThePanelHidesOrClosesOrAnotherPageOpens() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DarkroomState room = Studio.Room(doc);
        SessionView views = new(new Stage(SKRect.Create(539, 366), 1f), PanelState.Collapsed, DarkroomInterface.Views, Hidden: false);

        Assert.IsType<StripContent.Views>(Assert.Single(room.Strip(views).ToSeq()));
        Assert.True(room.Strip(views with { Stage = new Stage(SKRect.Create(539, 1), 1f) }).IsNone);
        Assert.True(room.Strip(views with { Hidden = true }).IsNone);
        Assert.True(room.Strip(views with { Panel = PanelState.Closed }).IsNone);
        Assert.True(room.Strip(views with { Tool = DarkroomInterface.Picture }).IsNone);
        Assert.True(room.Strip(views with { Tool = DarkroomInterface.Files }).IsNone);
    }

    [Fact]
    public async Task TheFilesPageIdentifiesTheSelectedLensMapAndTheExcludedColorTableInBothLayouts() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DarkroomState room = Studio.Room(doc) with { Queue = RenderQueue.Empty with { Output = OutputCapture.Default with { ExportStMap = true } } };
        static Seq<Item<Bound<bool>>> Companions(View view)
            => view switch {
                CollectionView<Bound<bool>> list => list.Items.Value.IfNone([]).Map(list.Face),
                View.Scroll scroll => Companions(scroll.Content),
                View.Flex flex => flex.Views.Bind(Companions),
                View.Grid or View.List or View.Layers or View.Fitted or View.Overflowing or View.Opening or View.Plotted or View.Mark or View.Text or View.Glyph
                    or View.Image or View.Native or View.Component => [],
            };

        Seq<Seq<Item<Bound<bool>>>> layouts = await RhinoHost.RunAsync((
            from store in use(Store.Open(StateSource.Held(room), new(CultureInfo.GetCultureInfo("en-US"))))
            from state in store.Now
            let form = new Form<DarkroomState>(state) { Layout = new(DarkroomInterface.Files) }
            select toSeq(PhysicalAxis.Items).Map(axis => Companions(FileRows.Body(room, (axis, 700f), form)).Strict()).Strict()).OnMainThread);

        Assert.All(layouts, rows => Assert.Collection(rows,
            lut => Assert.Equal((true, Some(".cube"), Some("All effects included")), (lut.Omitted, lut.Reading, lut.Note)),
            lens => Assert.Equal(("Lens map", false, Some(".exr"), Some("Depth in meters")), (lens.Name, lens.Omitted, lens.Reading, lens.Note))));
    }

    [Fact]
    public async Task BrowsingLooksTakesPriorityOverTheNightTimelineAndMorningHidesBoth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender shot = QueuedRender.Of(new RenderView.Active());
        DarkroomState room = Studio.Room(doc);
        SessionView views = new(new Stage(SKRect.Create(900, 700), 1f), PanelState.Docked, DarkroomInterface.Views, Hidden: false);
        RunReading run = room.Run with { Work = Some(Studio.Work(WorkStatus.Leased, [shot])), Alive = true, Kept = [shot.Id] };
        DarkroomState night = room with { Queue = room.Queue.Added(shot), Run = run };
        DarkroomState wall = night with { View = new DarkroomView { Wall = new WallState.Every(None, Some(shot.Id)) } };
        DarkroomState morning = night with { Run = run with { Work = Some(Studio.Work(WorkStatus.Completed, [shot])), Alive = false } };

        Assert.IsType<StripContent.Night>(Assert.Single(night.Strip(views).ToSeq()));
        Assert.IsType<StripContent.Looks>(Assert.Single(wall.Strip(views).ToSeq()));
        Assert.True(morning.Strip(views).IsNone);
        Assert.True(DarkroomPanes.Wall.Shown(morning, views));
        Assert.False(DarkroomPanes.Wall.Shown(morning, views with { Panel = PanelState.Closed }));
    }

    [Fact]
    public async Task OnlyTheViewsPageHatchesOwnersOfMissingAssetsAndIgnoresOtherRefusals() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DarkroomState room = Studio.Room(doc);
        Guid wall = Guid.NewGuid();
        Guid floor = Guid.NewGuid();
        RenderFinding texture = new(CheckGrade.Caution, Fault.Of(RhinoReason.Missing, "Stone.png")) {
            Asset = Some("Stone.png"), Owner = Some("Limestone"), Objects = [wall, floor],
        };
        RenderFinding other = new(CheckGrade.Refusal, Fault.Of(RhinoReason.Unwritable, Guid.NewGuid())) { Objects = [Guid.NewGuid()] };
        DarkroomState blocked = room with { Run = room.Run with { Findings = new RenderFindings([other, texture]) } };
        SessionView views = new(new Stage(SKRect.Create(900, 700), 1f), PanelState.Docked, DarkroomInterface.Views, Hidden: false);

        PictureKind.Isolated marked = Assert.IsType<PictureKind.Isolated>(blocked.Shown(views));

        Assert.True(marked.Hatch.IsSome);
        Assert.False(marked.DimOutside);
        Assert.Equal(toHashSet(Seq(wall, floor)), toHashSet(Assert.IsType<CoverageSource.Objects>(Assert.Single(marked.Mask.Layers).Source).Ids));
        Assert.IsType<PictureKind.Graded>(blocked.Shown(views with { Tool = DarkroomInterface.Picture }));
        Assert.IsType<PictureKind.Graded>(blocked.Shown(views with { Hidden = true }));
        Assert.IsType<PictureKind.Graded>((room with { Run = room.Run with { Findings = new RenderFindings([other]) } }).Shown(views));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TheKeyPlanUsesTheHorizontalFrustumPlacesEachCameraApartAndKeepsItForThePins() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        RenderView.Named left = new("West");
        QueuedRender west = QueuedRender.Of(left);
        QueuedRender east = QueuedRender.Of(new RenderView.Active());
        RenderQueue queue = RenderQueue.Empty.Added(west, east);
        ((double low, double high, double near) frustum, KeyPlanSnapshot map, Option<KeyPlanSnapshot> held) = await RhinoHost.RunAsync((
            from bounds in IO.lift(() => {
                _ = doc.Objects.AddSphere(new Sphere(Point3d.Origin, 3));
                Assert.NotNull(doc.Views.ActiveView);
                RhinoViewport viewport = doc.Views.ActiveView.ActiveViewport;
                _ = viewport.ChangeToPerspectiveProjection(symmetricFrustum: true, lensLength: 50d);
                viewport.SetCameraLocations(Point3d.Origin, new Point3d(-20, -10, 5));
                _ = doc.NamedViews.Add(left.View, viewport.Id);
                viewport.SetCameraLocations(Point3d.Origin, new Point3d(20, -10, 5));
                Assert.True(viewport.GetFrustum(out double low, out double high, out _, out _, out double near, out _));
                return (low, high, near);
            })
            from plan in KeyPlanSnapshot.Read(Studio.Room(doc) with { Queue = queue })
            select (bounds, plan, KeyPlanSnapshot.Held(doc))).OnMainThread);

        KeyPlanCamera chosen = Assert.Single(map.Cameras, camera => camera.Entry == west.Id);
        KeyPlanCamera live = Assert.Single(map.Cameras, camera => camera.Entry == east.Id);
        Assert.True(chosen.Position.X < live.Position.X);
        Assert.Equal(Some(map), held);
        Assert.Equal(double.Atan2(frustum.high - frustum.low, 2 * frustum.near), live.HalfFov, 1e-5);
    }
}
