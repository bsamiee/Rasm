using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Pictures;
using Darkroom.Queue;
using NodaTime;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Storage.Files;
using Rhino;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
public sealed class WorkspaceTests(Fixtures fixtures) {
    private static readonly Instant s_end = Instant.FromUtc(2026, 12, 17, 4, 30);

    // --- [RESULTS]

    [Fact]
    public async Task ARunShowsItsResultsOnceItEndsEvenWithAFailedViewAndOnlyTheNextRunShowsThemAgain() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Workspace room = Studio.Room(doc);
        Workspace After(JobState state) => room with { Run = room.Run with { Work = Some(Studio.Run((Studio.Shot("Pool"), state, 0))) } };
        Workspace finished = After(new JobState.Finished(s_end));
        Workspace closed = finished.CloseSheet();
        Workspace browsed = (closed with { Run = room.Run, View = closed.View with { Sheet = new SheetState.Compare(closed.View.Sheet.Seen) } }).CloseSheet();

        Assert.True(finished.ShowsResults);
        Assert.True(After(new JobState.Failed(s_end, "Out of memory")).ShowsResults);
        Assert.False(After(new JobState.Cancelled(s_end)).ShowsResults);
        Assert.False((browsed with { Run = finished.Run }).ShowsResults);
        Assert.True((browsed with { Run = After(new JobState.Finished(s_end)).Run }).ShowsResults);
    }

    [Fact]
    public async Task DeliveryTakesTheKeptViewsInTheListsOrderWithoutTheFailedAndTheUncheckedOnes() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (QueuedRender pool, QueuedRender court, QueuedRender gate, QueuedRender lobby, QueuedRender roof)
            = (Studio.Shot("Pool"), Studio.Shot("Court"), Studio.Shot("Gate"), Studio.Shot("Lobby"), Studio.Shot("Roof"));
        JobState finished = new JobState.Finished(s_end);
        RunReading run = new(Some(Studio.Run((gate, finished, 1), (roof, new JobState.Failed(s_end, "Missing texture"), 0), (court, finished, 1), (pool, finished, 1), (lobby, finished, 1))),
            new RenderFindings([]), []) {
            Kept = toHashMap(Seq(gate, roof, court, pool).Map(shot => (shot.Id, new KeptGeneration(shot.Id, SequenceNumber.MinValue, 1L, DateTime.UnixEpoch)))),
        };
        Workspace room = Studio.Room(doc) with {
            Run = run,
            Queue = new ViewList([pool, court, gate, lobby, roof], OutputCapture.Default),
            View = new WorkspaceView { LeftOut = [court.Id] },
        };

        Assert.Equal(Seq(pool, gate), room.CloseSheet().Deliverable);
    }

    // --- [PICTURES]

    [Fact]
    public async Task APreviewedLookShowsOnTheDocumentsPictureAloneAndLeavingItGivesTheDocumentsGradeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        EffectChain document = EffectCatalog.Standard.Initial;
        EffectChain Printed(float mix) => document.Applied(new EffectEdit.Insert(EffectSamples.Entry(Posterize.Default) with { Mix = mix })).ThrowIfFail();
        Look.Stack look = new(Guid.NewGuid(), "Ink", LookPlace.Document, Printed(0.25f));
        EffectChain hovered = Printed(0.75f);
        QueuedRender view = Studio.Shot("Pool") with { Look = Some(look.Id) };
        Workspace left = Studio.Room(doc) with {
            Looks = new([look], hasStudioFolder: false),
            Queue = new ViewList([view], OutputCapture.Default),
            View = new WorkspaceView { Entry = Some(view.Id) },
        };
        Workspace previewed = left with { View = left.View with { Preview = Some<PicturePreview>(new PicturePreview.Chain(hovered)) } };
        SessionView picture = new(new Stage(SKRect.Create(1280, 800), 1f), PanelState.Docked, PanelInterface.Picture, Hidden: false);

        Assert.Equal(new PictureKind.Graded(hovered), previewed.Shown(picture));
        Assert.Equal(new PictureKind.Graded(look.Effects), previewed.Shown(picture with { Tool = PanelInterface.Views }));
        Assert.Equal(new PictureKind.Graded(document), left.Shown(picture));
    }

    // --- [PANEL]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task TheDarkroomCommandReselectsTheSameSessionAfterChangingTabs() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<Unit> open = Macro.Of(FinishingPanel.Interface.Open).Run(doc);
        IO<bool> visible = FinishingPanel.Definition.Host.Visible(doc, isSelectedTab: true);

        (bool same, PanelState inactive, bool hidden, PanelState reopened, bool selected) = await RhinoHost.RunAsync((
            from opened in FinishingPanel.Interface.Show(doc, expand: true)
            from present in visible
            from ready in IO.lift(() => Assert.True(present, "The Darkroom panel did not open"))
            let changes = HostEvent.Of(opened.Session.Changed)
            from closed in RhinoHost.Observed(changes.Choose(static state => state.Layout.Panel != PanelState.Docked ? Some(state.Layout.Panel) : None),
                IO.lift(() => Rhino.UI.Panels.OpenPanel(Rhino.UI.PanelIds.Layers, makeSelectedPanel: true)))
            from shown in visible
            from again in FinishingPanel.Interface.Show(doc)
            from restored in RhinoHost.Observed(changes.Choose(state => state.Layout.Panel != closed ? Some(state.Layout.Panel) : None), open)
            from active in visible
            from left in FinishingPanel.Interface.Toggle(doc, PanelState.Closed)
            select (ReferenceEquals(opened.Session, again.Session), closed, !shown, restored, active)).OnMainThread);

        Assert.True(same);
        Assert.Equal((PanelState.Closed, true), (inactive, hidden));
        Assert.Equal((PanelState.Docked, true), (reopened, selected));
    }
}
