using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Counter : IDefined<ObjectDefinition> {
    internal static ConditionalWeakTable<IDocumentObject, CanvasObjectScope<int>> Controls { get; } = [];

    public static ObjectDefinition Definition { get; } = new CanvasObjectDefinition<int>(
        new(0x33498a29, 0x89b0, 0x4b94, 0xb9, 0x76, 0xb7, 0x6d, 0xb5, 0x3b, 0x93, 0x82), 5, static scope => {
            Controls.AddOrUpdate(scope.Owner, scope);
            return new Body();
        });
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class GestureTests {
    [Fact]
    public Task RadioChoicesFollowTheStoredEnumAcrossUndoEvenWhenTheMenuOrderDiffers()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let relay = new Relay()
            from placed in IO.lift(() => Assert.True(document.Objects.Add(relay)))
            let state = ObjectValue.Of(relay, nameof(IsolatedWires), IsolatedWires.Pins, relay.Nomen)
            let choices = Assert.IsType<CanvasAction.Choice>(CanvasAction.Choose(state, [
                (new(nameof(IsolatedWires.Outputs), ""), IsolatedWires.Outputs),
                (new(nameof(IsolatedWires.Inputs), ""), IsolatedWires.Inputs),
                (new(nameof(IsolatedWires.Pins), ""), IsolatedWires.Pins),
            ]))
            from selected in choices.Items[0].Select
            from stored in state.Read
            from after in choices.Checked.Read
            from undone in IO.lift(document.Undo.Undo)
            from before in choices.Checked.Read
            from observed in IO.lift(() => {
                Assert.Equal(IsolatedWires.Outputs, stored);
                Assert.Equal((true, false, false), (after(0), after(1), after(2)));
                Assert.Equal((false, false, true), (before(0), before(1), before(2)));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task EscapeRestoresThePressedFrameAndALateMouseUpCannotCommitTheCancelledDrag()
        => RhinoHost.RunAsync((
            from control in use(static () => new FlexControl())
            let positions = Atom(Seq<RectangleF>())
            let start = new RectangleF(15, 25, 100, 60)
            let prior = control.ResponsivesBackwards.ToArray()
            from dragging in (
                from attached in CanvasDrag.Frame(control, start, start.Size, start.Size,
                    bounds => IO.lift(() => positions.Swap(rows => rows.Add(bounds))).Map(unit))
                let responder = Assert.Single(control.ResponsivesBackwards.Except(prior)).Responder
                from observed in IO.lift(() => {
                    ResponseMouseArgs press = new(new MouseEventArgs(MouseButtons.Primary, Keys.None, start.Center));
                    ResponseMouseArgs move = new(new MouseEventArgs(MouseButtons.Primary, Keys.None, new PointF(85, 55)));
                    ResponseMouseArgs release = new(new MouseEventArgs(MouseButtons.None, Keys.None, new PointF(85, 55)));
                    Assert.Equal(Response.Capture, responder.MouseDown(press));
                    Assert.Equal(Response.Handled, responder.MouseDown(press));
                    Assert.Equal(Response.Handled, responder.MouseDrag(move));
                    Assert.Equal(Response.Release, responder.KeyDown(new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown)));
                    Assert.Equal(Response.Ignored, responder.MouseUp(release));
                    Assert.Equal([new RectangleF(35, 25, 100, 60), start], positions.Value);
                    Assert.Equal(Response.Capture, responder.MouseDown(press));
                    Assert.Equal(Response.Handled, responder.MouseDrag(move));
                    Assert.Equal(Response.Release, responder.MouseUp(release));
                    Assert.Equal(Response.Ignored, responder.KeyDown(new KeyEventArgs(Keys.Escape, KeyEventType.KeyDown)));
                    Assert.Equal(new RectangleF(35, 25, 100, 60), responder.RegionBoundary);
                })
                select unit).Bracket()
            from detached in IO.lift(() => Assert.Equal(prior, control.ResponsivesBackwards))
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task TwoDragsOnOneControlUndoSeparatelyAndRedoTheirFinalValuesUnderTheAuthorsVerb()
        => RhinoHost.RunAsync(RhinoHost.Bound(
            from document in GrasshopperHost.Inert
            let counter = new CanvasObjectHost<Counter, int>()
            from placed in DocumentEdit.Apply(document, ("Place", nameof(Counter)), new DocumentEdit.Place(new ObjectSource.Instance(counter), PointF.Empty))
            from scope in IO.lift(() => {
                counter.Attributes.Layout(Shape.Default);
                Assert.True(Counter.Controls.TryGetValue(counter, out CanvasObjectScope<int>? control));
                return Assert.IsType<CanvasObjectScope<int>>(control);
            })
            let name = new VerbNoun("Increase", nameof(Counter))
            let first = Guid.NewGuid()
            let second = Guid.NewGuid()
            from started in scope.Update(name, static value => value + 3, first)
            from moved in scope.Update(name, static value => value * 2, first)
            from changed in scope.Update(name, static value => value + 7, second)
            from unchanged in scope.Update(name, static value => value, Guid.NewGuid())
            let newest = document.Undo.FirstUndo.Record.Name
            from undone in IO.lift(document.Undo.Undo)
            from prior in scope.State.Read
            from reversed in IO.lift(document.Undo.Undo)
            from initial in scope.State.Read
            from replayed in IO.lift(document.Undo.Redo)
            from intermediate in scope.State.Read
            from redone in IO.lift(document.Undo.Redo)
            from final in scope.State.Read
            from observed in IO.lift(() => {
                Assert.Equal((name.Verbs, name.Nouns), (newest.Verbs, newest.Nouns));
                Assert.Equal((16, 5, 16, 23), (prior, initial, intermediate, final));
            })
            select unit));
}
