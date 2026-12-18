using Darkroom.Interface;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.UI.Mounting;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

[Collection<Renders>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PanelTests(Fixtures fixtures) {
    [Fact]
    public async Task TheDarkroomCommandFoldsAndReopensTheSameSession() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        ShownInterface<DarkroomState> shown = await RhinoHost.RunAsync(DarkroomPanel.Interface.Show(doc, expand: true).OnMainThread);
        IO<Unit> toggle = Macro.Of(DarkroomPanel.Open).Run(doc);
        HostEvent<SessionState> changes = HostEvent.Of(shown.Session.Changed);

        _ = await RhinoHost.RunAsync(RhinoHost.Observed(
            changes.Choose(static state => state.Layout.Panel == PanelState.Collapsed ? Some(state) : None), toggle, TimeSpan.FromSeconds(10)));
        ShownInterface<DarkroomState> folded = await RhinoHost.RunAsync(DarkroomPanel.Interface.Show(doc, expand: false).OnMainThread);
        SessionState resting = await RhinoHost.RunAsync(folded.Session.Shown);
        _ = await RhinoHost.RunAsync(RhinoHost.Observed(
            changes.Choose(static state => state.Layout.Panel == PanelState.Docked ? Some(state) : None), toggle, TimeSpan.FromSeconds(10)));

        Assert.Same(shown.Session, folded.Session);
        Assert.Equal(PanelState.Collapsed, resting.Layout.Panel);
        Assert.Equal(PanelState.Docked, (await RhinoHost.RunAsync(shown.Session.Shown)).Layout.Panel);
    }
}
