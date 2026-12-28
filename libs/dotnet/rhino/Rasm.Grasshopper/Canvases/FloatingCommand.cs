using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union FloatingPlacement(
    FloatingPosition, PointF, Func<Document, Option<PointF>>, ObjectQuery, (ObjectQuery Query, Func<IAttributes, PointF> Locate)) {
    internal Option<(ObjectQuery Query, Func<IAttributes, PointF> Locate)> Objects
        => this switch {
            ObjectQuery query => Some((query, fun(static (IAttributes attributes) => attributes.Pivot))),
            ValueTuple<ObjectQuery, Func<IAttributes, PointF>>(var query, var locate) => Some((query, locate)),
            FloatingPosition or PointF or Func<Document, Option<PointF>> or null => None,
        };
}

public sealed record FloatingCommand(string Id, CanvasCommand Command, FloatingPlacement Placement) {
    public Option<Color> Colour { get; init; }
    public Option<Color> CheckedColour { get; init; }
    public Option<FloatingButtonHandler> MouseDown { get; init; }
    public Option<FloatingButtonHandler> MouseUp { get; init; }
    public HostEvent<Unit> Changed { get; init; } = HostEvent.Empty<Unit>();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FloatingCommands {
    extension(Canvas canvas) {
        public IO<Unit> Float(FloatingCommand command) => Scopes.Attached(Floated(canvas, command)).OnMainThread;
    }

    private static IO<Unit> Floated(Canvas canvas, FloatingCommand item)
        => from buttons in IO.lift(() => canvas.FloatingButtons)
           from valid in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(item.Id)
               && (item.Command.Action is CanvasAction.Run or CanvasAction.Toggle or CanvasAction.Number
                   || (item.Command.Action is CanvasAction.Picked && item.Placement.Objects.IsSome))
               && (item.Placement switch {
                   FloatingPosition corner => Enum.IsDefined(corner) && corner is not FloatingPosition.Anchored,
                   PointF point => Finite(point),
                   Func<Document, Option<PointF>> or ObjectQuery or ValueTuple<ObjectQuery, Func<IAttributes, PointF>> => true,
                   null => false,
               }), RhinoReason.Invalid, item.Id))
           from created in Scopes.Acquired(IO.lift(() =>
               from unused in Fault.Unless(!buttons.IsDefined(item.Id), RhinoReason.Taken, item.Id)
               select Added(canvas, item, buttons)),
               held => IO.lift(() => Optional(buttons.FindByName(item.Id)).Filter(current => ReferenceEquals(current, held)).Iter(current => {
                   current.Enabled = false;
                   buttons.Close(item.Id);
               })).OnMainThread)
           let normal = created.Colour
           let redraw = IO.lift(canvas.ScheduleRedraw)
           let refresh = Refreshed(canvas, item, created) >> redraw
           let colour = fun((bool active) => IO.lift(() => created.ModifyColour(active
               ? item.CheckedColour.IfNone(() => canvas.Skin.Shades[ShadeKind.NormalSelected].Apex) : normal)) >> redraw)
           from followed in item.Command.Action switch {
               CanvasAction.Number number => Numeric(canvas, item, created, number),
               CanvasAction.Toggle toggle => toggle.State.Read.Bind(colour) >> toggle.State.Changed(colour)
                   >> CanvasAppearance.Watch(canvas).Within(_ => toggle.State.Read.Bind(colour)),
               CanvasAction.Picked or CanvasAction.Run or CanvasAction.Choice or CanvasAction.Group => unitIO,
           }
           from refreshed in refresh >> CanvasEvents.Follow(canvas, refresh)
               >> (item.Changed + HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler,
                   handler => canvas.ProjectionChanged -= handler).Signal()).PerTurn().Within(_ => refresh)
           select unit;

    private static IO<Unit> Numeric(Canvas canvas, FloatingCommand item, FloatingButton button, CanvasAction.Number number) {
        IO<Unit> Show(UiNumber value) => IO.lift(() => button.MakeNumeric(value, number.IconState.ValueUnsafe())).OnMainThread;
        return number.State.Read.Bind(Show) >> number.State.Changed(Show)
            >> HostEvent.Of<FloatingButtonEventArgs<UiNumber>>(handler => button.ValueChanged += handler, handler => button.ValueChanged -= handler)
                .Within(args => number.State.Read.Bind(current => current.EqualsFull(args.NewValue) ? unitIO
                    : Current(canvas, item.Placement).Exists(target => item.Command.Available(canvas, target.Pick))
                        ? number.State.Write(args.NewValue).Ensuring(number.State.Read.Bind(Show)) : Show(current)));
    }

    private sealed record FloatingTarget(Document? Document, IDocumentObject? Object = null, Option<PointF> Anchor = default) {
        internal Option<SelectionResult> Pick => Object is { Document: not null } owner ? Anchor.Map(point => CanvasEvents.Pick(owner, point)) : None;

        internal bool Matches(FloatingTarget? prior)
            => prior is not null && ReferenceEquals(prior.Document, Document) && ReferenceEquals(prior.Object, Object);
    }

    private static Option<FloatingTarget> Current(Canvas canvas, FloatingPlacement placement)
        => placement switch {
            FloatingPosition or PointF or null => new FloatingTarget(canvas.Document),
            Func<Document, Option<PointF>> resolve =>
                from document in Optional(canvas.Document)
                from anchor in resolve(document)
                where Finite(anchor)
                select new FloatingTarget(document, Anchor: Some(anchor)),
            ObjectQuery or ValueTuple<ObjectQuery, Func<IAttributes, PointF>> =>
                from document in Optional(canvas.Document)
                from sought in placement.Objects
                from owner in sought.Query.Find(document) is [var only] ? Some(only) : None
                let anchor = sought.Locate(owner.Attributes)
                where Finite(anchor)
                select new FloatingTarget(document, owner, Some(anchor)),
        };

    private static FloatingButton Added(Canvas canvas, FloatingCommand item, FloatingButtonCollection buttons) {
        FloatingTarget? pressed = null;
        Option<FloatingTarget> Target(FloatingButton button)
            => button.Enabled ? Current(canvas, item.Placement).Filter(target => item.Command.Available(canvas, target.Pick)) : None;
        Response Down(FloatingButton button, MouseEventArgs args) {
            pressed = args.Buttons is MouseButtons.Primary ? Target(button).ValueUnsafe() : null;
            return pressed is null ? Response.Ignored : item.MouseDown.Map(relay => relay(button, args)).IfNone(Response.Ignored);
        }

        Response Up(FloatingButton button, MouseEventArgs args)
            => Target(button).Exists(target => target.Matches(pressed)) ? item.MouseUp.Map(relay => relay(button, args)).IfNone(Response.Ignored) : Response.Ignored;
        Response Click(FloatingButton button, MouseEventArgs _) {
            FloatingTarget? prior = Interlocked.Exchange(ref pressed, value: null);
            return Target(button).Filter(target => target.Matches(prior)).Map(target => item.Command.Execute(canvas, target.Pick).Return(Response.Handled))
                .IfNone(Response.Ignored);
        }

        string info = item.Command.Nomen.Info;
        IIcon? icon = item.Command.Icon.ValueUnsafe();
        Color? colour = item.Colour.ToNullable();
        _ = item.Placement switch {
            FloatingPosition corner => fun(() => buttons.Add(corner, item.Id, info, colour, icon, Click, Down, Up))(),
            var placement => fun(() => buttons.AddAnchored(placement is PointF point ? point : PointF.Empty, item.Id, info, colour, icon, Click, Down, Up))(),
        };
        return buttons[item.Id];
    }

    private static IO<Unit> Refreshed(Canvas canvas, FloatingCommand item, FloatingButton button)
        => IO.lift(() => {
            Option<FloatingTarget> current = Current(canvas, item.Placement);
            button.Enabled = current.Exists(target => item.Command.Available(canvas, target.Pick));
            _ = current.Match(Some: target => target.Anchor.Iter(point => {
                button.ModifyAnchor(point, immediate: true);
                button.Show();
            }), None: fun(button.Hide));
        });

    private static bool Finite(PointF point) => float.IsFinite(point.X) && float.IsFinite(point.Y);
}
