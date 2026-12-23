using Eto.Drawing;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class ExtensionTests {
    [Fact]
    public Task AnInlineEditCannotTargetAnObjectFromAPreviousCanvasDocument()
        => RhinoHost.RunAsync((
            from previous in GrasshopperHost.Inert
            from current in GrasshopperHost.Inert
            from canvas in use(() => new Canvas { Document = current })
            let relay = new Relay()
            from placed in IO.lift(() => Assert.True(previous.Objects.Add(relay)))
            from failed in CanvasView.Edit(canvas, new RectangleF(0, 0, 80, 30), relay, 7,
                value => [new DocumentEdit.Assign(relay, Grasshopper2.Data.Garden.TreeFromList([value]))]).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal(previous.Identity, Expect.FailedReason(failed, RhinoReason.Mismatched).Subject);
                Assert.Empty(previous.Undo.CentralUndoSequence);
                Assert.Empty(current.Undo.CentralUndoSequence);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task AColourCycleRollsBackEarlierRestrictionsAndFloatingButtonsAndLeavesBothCanvasSkinsIntact()
        => RhinoHost.RunAsync((
            from canvas in use(static () => new Canvas { WindowSelectObjects = true, WindowSelectGroups = false, WindowSelectWires = true })
            let lit = canvas.SkinLit
            let dim = canvas.SkinDim
            let focus = canvas.FocusObject
            let floating = new CanvasExtension.Floating(nameof(CanvasExtension.Floating), new CanvasCommand(new("Inspect", "Inspect the model"), new CanvasAction.Run(static _ => unitIO)),
                new FloatingPlacement.Corner(FloatingPosition.TopRight))
            let face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex
            let side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab
            let theme = new GrasshopperTheme("Cycle") {
                Layers = [_ => [new SkinEdit.Set(face, Binding.Inherit(side)), new SkinEdit.Set(side, Binding.Inherit(face))]],
            }
            from refused in CanvasExtension.Attach(canvas, new CanvasExtension.Denied(CanvasAllowance.SelectObject), floating, new CanvasExtension.Styled(theme))
                .Bracket().Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal("Lit.Shade.Slab.Normal", Expect.FailedReason(refused, RhinoReason.Invalid).Subject);
                Assert.Same(lit, canvas.SkinLit);
                Assert.Same(dim, canvas.SkinDim);
                Assert.Same(focus, canvas.FocusObject);
                Assert.True(canvas.AllowedActions.AllowObjectSelect);
                Assert.Equal((true, false, true), (canvas.WindowSelectObjects, canvas.WindowSelectGroups, canvas.WindowSelectWires));
                Assert.False(canvas.FloatingButtons.IsDefined(floating.Id));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task CommandsRequiringADeniedAllowanceStayUnavailableThroughNestedGroupsUntilTheDenialReleases()
        => RhinoHost.RunAsync((
            from canvas in use(static () => new Canvas())
            let child = new CanvasCommand(new("Pan", "Pan the view"), new CanvasAction.Run(static _ => unitIO))
            let menu = new CanvasCommand(new("Arrange", "Arrange objects"), new CanvasAction.Group(child)) { Requires = [CanvasAllowance.Drag] }
            let nested = child.Under(menu)
            from denied in (
                from attached in CanvasExtension.Attach(canvas, new CanvasExtension.Denied(CanvasAllowance.Drag))
                from observed in IO.lift(() => {
                    Assert.False(canvas.AllowedActions.AllowDrag);
                    Assert.Equal((false, false, true), (menu.Available(canvas, None), nested.Available(canvas, None), child.Available(canvas, None)));
                })
                select unit).Bracket()
            from released in IO.lift(() => {
                Assert.True(canvas.AllowedActions.AllowDrag);
                Assert.Equal((true, true), (menu.Available(canvas, None), nested.Available(canvas, None)));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task ScopedWiringHonoursEitherVetoAtBothEndsAndRestoresTheOriginalFilters()
        => RhinoHost.RunAsync((
            from canvas in use(static () => new Canvas())
            let actions = canvas.AllowedActions
            let locked = new Relay()
            let open = new Relay()
            let sink = new Relay()
            let other = new Relay()
            let make = actions.MakeWireFilter = wire => wire.source != locked
            let protect = actions.DeleteWireFilter = wire => wire.target == sink
            let focus = canvas.FocusObject
            let policy = new CanvasExtension.Wiring((_, target) => target != sink, (source, _) => source == locked)
            from applied in (
                from attached in CanvasExtension.Attach(canvas, policy)
                from observed in IO.lift(() => {
                    Assert.False(actions.MakeWireFilter((locked, other)));
                    Assert.False(actions.MakeWireFilter((open, sink)));
                    Assert.True(actions.MakeWireFilter((open, other)));
                    Assert.True(actions.DeleteWireFilter((locked, other)));
                    Assert.True(actions.DeleteWireFilter((open, sink)));
                    Assert.False(actions.DeleteWireFilter((open, other)));
                    Assert.False(actions.AllowModifyWire);
                    Assert.False(actions.AllowWireMenu);
                })
                select unit).Bracket()
            from released in IO.lift(() => {
                Assert.Same(make, actions.MakeWireFilter);
                Assert.Same(protect, actions.DeleteWireFilter);
                Assert.Same(focus, canvas.FocusObject);
                Assert.True(actions.AllowModifyWire);
                Assert.True(actions.AllowWireMenu);
            })
            select unit).Bracket().OnMainThread);
}
