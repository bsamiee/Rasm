using Eto.Drawing;
using Grasshopper2.Data;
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

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CanvasTests {
    [Fact]
    public Task AnInlineEditCannotTargetAnObjectFromAPreviousCanvasDocument()
        => RhinoHost.RunAsync((
            from previous in GrasshopperHost.Inert
            from current in GrasshopperHost.Inert
            from canvas in use(() => new Canvas { Document = current })
            let relay = new Relay()
            from placed in IO.lift(() => Assert.True(previous.Objects.Add(relay)))
            from failed in canvas.EditInline(relay, new RectangleF(0, 0, 80, 30), Garden.Pear(7),
                value => Seq(DocumentEdit.SetData(relay, Garden.TreeFromList([value.Item])))).Try().Run().As()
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
            let floating = new FloatingCommand("inspect", CanvasCommand.Run(new("Inspect", "Inspect the model"), static _ => unitIO), FloatingPosition.TopRight)
            let face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex
            let side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab
            let theme = new GrasshopperTheme("Cycle") {
                Layers = [skin => skin.Set(side, Colors.Red), skin => skin.Inherit(face, side), skin => skin.Inherit(side, face)],
            }
            from refused in (canvas.Deny(static actions => actions.AllowObjectSelect) >> canvas.Float(floating) >> theme.Scoped(canvas)).Bracket().Try().Run().As()
            from observed in IO.lift(() => {
                Fault<RhinoReason> cycle = Expect.FailedReason(refused, RhinoReason.Invalid);
                Assert.Equal(theme.Name, cycle.Subject);
                Assert.Contains("Lit.Shade.Slab.Normal", Assert.Single(cycle.Inner.ToSeq()).Message, StringComparison.Ordinal);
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
            let child = CanvasCommand.Run(new("Pan", "Pan the view"), static _ => unitIO)
            let menu = CanvasCommand.Group(new("Arrange", "Arrange objects"), child) with { Requires = static actions => actions.AllowDrag }
            let nested = child.Under(menu)
            from denied in (
                from attached in canvas.Deny(static actions => actions.AllowDrag)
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
    public Task TwoPlugInsReleaseOneDenialInAnyOrderAndTheLastOneHandsTheCanvasBack()
        => RhinoHost.RunAsync((
            from canvas in use(static () => new Canvas { WindowSelectWires = true })
            let denied = canvas.Deny(static actions => actions.AllowDrag, static actions => actions.AlloWireSelect)
            let held = fun(() => (canvas.AllowedActions.AllowDrag, canvas.WindowSelectWires))
            from first in Scopes.Owned(denied)
            from second in Scopes.Owned(denied)
            from released in first.Release
            from still in IO.lift(held)
            from ended in second.Release
            from observed in IO.lift(() => Assert.Equal(((false, false), (true, true)), (still, held())))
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
            from applied in (
                from attached in canvas.FilterWires((_, target) => target != sink, (source, _) => source == locked)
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
