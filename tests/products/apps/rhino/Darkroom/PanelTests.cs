using Darkroom.Interface.Views;
using Darkroom.Interface;
using Darkroom.Queue.Planning;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Skia.Editing;
using Rasm.Skia.Mounting;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<Studio>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PanelTests(Fixtures fixtures) {
    [Fact]
    public async Task DuplicateSelectsTheNewCopyBesideTheOriginal() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        QueuedRender source = QueuedRender.Of(new RenderView.Active()) with { Name = Some("Terrace") };
        DarkroomState after = await RhinoHost.RunAsync((
            from queued in RenderQueue.Of(doc).Write(new Commit<RenderQueue>("Queue Terrace", queue => queue.Added(source)))
            from selected in DarkroomState.Write(doc, view => view with { Entry = Some(source.Id) })
            let state = DarkroomState.Of(doc)
            from shown in state.Read
            let actions = ViewRows.Entries.Face(Assert.Single(shown), source).Actions
            let duplicate = Assert.Single(actions.OfType<Rasm.Skia.Interfaces.Operation<QueuedRender>>(), static action => action.Name == Some("Duplicate"))
            from copied in IO.lift(duplicate.Effect(source)).Flatten()
            from result in state.Read
            select Assert.Single(result)).OnMainThread);

        QueuedRender copy = Assert.Single(after.Queue.Entries.Tail);
        Assert.Equal((Some("Terrace copy"), Some(copy.Id)), (copy.Name, after.View.Entry));
    }

    [Fact]
    public async Task TheDarkroomCommandReselectsTheSameSessionAfterChangingTabs() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<Unit> open = Macro.Of(DarkroomPanel.Open).Run(doc);
        IO<bool> visible = DarkroomPanel.Definition.Host.Visible(doc, isSelectedTab: true);
        (bool same, PanelState inactive, bool hidden, PanelState reopened, bool selected) = await RhinoHost.RunAsync((
            from opened in DarkroomPanel.Interface.Show(doc, expand: true)
            from present in visible
            from ready in IO.lift(() => Assert.True(present, "The Darkroom panel did not open"))
            let changes = HostEvent.Of(opened.Session.Changed)
            from closed in RhinoHost.Observed(changes.Choose(static state => state.Layout.Panel != PanelState.Docked ? Some(state.Layout.Panel) : None),
                IO.lift(() => Rhino.UI.Panels.OpenPanel(Rhino.UI.PanelIds.Layers, makeSelectedPanel: true)))
            from shown in visible
            from again in DarkroomPanel.Interface.Show(doc)
            from restored in RhinoHost.Observed(changes.Choose(state => state.Layout.Panel != closed ? Some(state.Layout.Panel) : None), open)
            from active in visible
            from left in DarkroomPanel.Interface.Toggle(doc, PanelState.Closed)
            select (ReferenceEquals(opened.Session, again.Session), closed, !shown, restored, active)).OnMainThread);

        Assert.True(same);
        Assert.Equal((PanelState.Closed, true), (inactive, hidden));
        Assert.Equal((PanelState.Docked, true), (reopened, selected));
    }
}
