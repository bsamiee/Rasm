using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CanvasTests {
    [Fact]
    public Task DenialsAndFloatingCommandsHoldForNestedCommandsUntilTheirScopeEnds()
        => RhinoHost.RunAsync((
            from canvas in use(static () => new Canvas { WindowSelectObjects = true, WindowSelectGroups = false, WindowSelectWires = true })
            let pan = CanvasCommand.Run(new("Pan", "Pan the view"), static _ => unitIO)
            let menu = CanvasCommand.Group(new("Arrange", "Arrange objects"), pan) with { Requires = static actions => actions.AllowDrag }
            let nested = pan.Under(menu)
            let floating = new FloatingCommand("pan", pan, FloatingPosition.TopRight)
            let state = fun(() => (Drag: canvas.AllowedActions.AllowDrag,
                Selects: (canvas.WindowSelectObjects, canvas.WindowSelectGroups, canvas.WindowSelectWires),
                Commands: (menu.Available(canvas), nested.Available(canvas), pan.Available(canvas)), Floats: canvas.FloatingButtons.IsDefined(floating.Id)))
            let focus = canvas.FocusObject
            from denied in (
                from attached in canvas.Deny(static actions => actions.AllowDrag, static actions => actions.AllowObjectSelect)
                from shown in canvas.Float(floating)
                select state()).Bracket()
            from observed in IO.lift(() => {
                Assert.Equal((false, (false, false, false), (false, false, true), true), denied);
                Assert.Equal((true, (true, false, true), (true, true, true), false), state());
                Assert.Same(focus, canvas.FocusObject);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task WireFiltersAddToTheCanvasOwnAtBothEndsAndLeaveThemAsTheyWere()
        => RhinoHost.RunAsync((
            from canvas in use(static () => new Canvas())
            let actions = canvas.AllowedActions
            let locked = new Relay()
            let sink = new Relay()
            let open = new Relay()
            let make = actions.MakeWireFilter = wire => wire.source != locked
            let protect = actions.DeleteWireFilter = wire => wire.target == sink
            from applied in (
                from attached in canvas.FilterWires((_, target) => target != sink, (source, _) => source == locked)
                from observed in IO.lift(() => {
                    Assert.Equal((false, false, true), (actions.MakeWireFilter((locked, open)), actions.MakeWireFilter((open, sink)), actions.MakeWireFilter((open, locked))));
                    Assert.Equal((true, true, false), (actions.DeleteWireFilter((locked, open)), actions.DeleteWireFilter((open, sink)), actions.DeleteWireFilter((open, locked))));
                    Assert.Equal((false, false), (actions.AllowModifyWire, actions.AllowWireMenu));
                })
                select unit).Bracket()
            from released in IO.lift(() => {
                Assert.Same(make, actions.MakeWireFilter);
                Assert.Same(protect, actions.DeleteWireFilter);
                Assert.Equal((true, true), (actions.AllowModifyWire, actions.AllowWireMenu));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task AnInlineEditRefusesAnObjectOfAnotherDefinition()
        => RhinoHost.RunAsync((
            from previous in GrasshopperHost.Inert
            from current in GrasshopperHost.Inert
            from canvas in use(() => new Canvas { Document = current })
            let relay = new Relay()
            from placed in IO.lift(() => Assert.True(previous.Objects.Add(relay)))
            from failed in canvas.EditInline(relay, new RectangleF(0, 0, 80, 30), Garden.Pear(7), static _ => Seq<DocumentEdit>()).Try().Run().As()
            from observed in IO.lift(() => Assert.Equal(previous.Identity, Expect.FailedReason(failed, RhinoReason.Mismatched).Subject))
            select unit).Bracket().OnMainThread);
}
