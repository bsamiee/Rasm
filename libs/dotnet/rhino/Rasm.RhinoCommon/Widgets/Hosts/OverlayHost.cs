using System.Drawing;
using System.Globalization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class OverlayHost<TState> where TState : notnull {

    // --- [STATE]

    private readonly WidgetSource<TState>.State _source;
    private readonly RhinoDoc _document;
    private readonly IO<(Widget Widget, WidgetState<TState> State)> _defined;
    private readonly Guid _group = Guid.NewGuid();
    private readonly Atom<(Widget Widget, WidgetState<TState> State, Func<ThemeKey, Fin<Unicolour>> Palette)> _current;
    private readonly Atom<Option<WidgetPart>> _hovered = Atom(Option<WidgetPart>.None);
    private readonly Atom<Option<WidgetPart>> _pressed = Atom(Option<WidgetPart>.None);
    private readonly Atom<Seq<UserInterfaceObjectBase>> _objects = Atom(Seq<UserInterfaceObjectBase>());
    private readonly Atom<Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>> _grips = Atom(Seq<(GripUserInterfaceObject Grip, WidgetPart Part)>());

    private OverlayHost(WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, (Widget, WidgetState<TState>, Func<ThemeKey, Fin<Unicolour>>) first)
        => (_source, _document, _defined, _current) = (source, document, defined, Atom(first));

    private Widget Shown => _current.Value.Widget;

    private ScalarScope Scope
        => ScalarScope.Resting((part, state) => (state == WidgetStyleState.Hover && _hovered.Value.Exists(held => ReferenceEquals(held.Origin, part.Origin)))
                || (state == WidgetStyleState.Pressed && _pressed.Value.Exists(held => ReferenceEquals(held.Origin, part.Origin)))
                || (state == WidgetStyleState.Disabled && !part.Enabled),
            KeyModifiers.None,
            ModelAidSettings.MousePickboxRadius);

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs)
        => from first in defined
           from palette in Paletted
           let host = new OverlayHost<TState>(source, document, defined, (first.Widget, first.State, palette))
           from added in host.Added
           from removed in Products.Released(host.Removed)
           select (new ShownWidget(IO.lift(() => host.Bounds), needs) {
               Targets = IO.lift(() => host.Shown.Targets(host.Scope)),
               Painted = pipeline => IO.lift(() => host.Paint(pipeline)),
               Pressed = (doc, line) => host.Hit(line).Match(Some: part => host.Run(doc, part), None: static () => unitIO),
           }, host.Refreshed);

    private static IO<Func<ThemeKey, Fin<Unicolour>>> Paletted
        => RhinoTheme.HostPalette.Map(static palette => (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))));

    private IO<Unit> Added
        => _source.Residence is Residence.Drawn
            ? unitIO
            : IO.lift(() => Objects).Bind(objects => objects.Traverse(item => Products.Accepted(() => Registered(item))).As()).Map(static _ => unit).OnMainThread;

    private bool Registered(UserInterfaceObjectBase item)
        => _source.Residence is Residence.Overlay { Document.IsNone: true } ? item.RegisterForAllDocuments() : _document.ViewUserInterface.Add(item, _group);

    private IO<Unit> Removed
        => IO.lift(() => _source.Residence is Residence.Overlay { Document.IsNone: true }
            ? _objects.Value.Iter(static item => item.Unregister())
            : ignore(_document.ViewUserInterface.RemoveByGroupId(_group))).OnMainThread;

    private Seq<UserInterfaceObjectBase> Objects
        => _objects.Swap(_ => Seq<UserInterfaceObjectBase>(new PartControl(this) {
            BoundToActiveView = _source.Residence is Residence.Overlay { View: ViewScope.Active },
            DisplayOrder = 1,
        })
            + _grips.Swap(_ => Shown.Parts.Choose(part => Gripped(part).Map(grip => (grip, part)))).Map(static row => (UserInterfaceObjectBase)row.Grip));

    internal IO<Unit> Refreshed
        => (from held in _defined
            from palette in Paletted
            from installed in _current.SwapIO(_ => (held.Widget, held.State, palette))
            from placed in _pressed.Value.IsSome
                ? IO.lift(() => _grips.Value.Iter(row => row.Grip.GripLocation = Anchor(row.Part)))
                : Removed.Bind(_ => Added)
            from redrawn in IO.lift(() => _document.Views.Redraw())
            select unit).OnMainThread;

    // --- [GRIPS]

    private Option<GripUserInterfaceObject> Gripped(WidgetPart part)
        => part.Input switch {
            PartInput.Hold { Drag.Motions: [Motion.Translate { Axes: var axes, Plane: var plane }] } when axes == Axes.X || axes == Axes.Y || axes == Axes.Z
                => Some<GripUserInterfaceObject>(new AxisGrip(this, part, axes.Along(plane).Head.IfNone(plane.ZAxis))),
            PartInput.Hold { Drag.Motions: [Motion.Rotate rotate] } => Some<GripUserInterfaceObject>(new TurnGrip(this, part, rotate)),
            PartInput.Hold { Drag.Motions: [Motion.Along along] } => Some<GripUserInterfaceObject>(new PathGrip(this, part, along)),
            PartInput.Hold { Drag: { Motions: [Motion.Translate] } drag } => Some<GripUserInterfaceObject>(new FreeGrip(this, part, drag)),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Hold or PartInput.Enclose or PartInput.Carry => None,
        };

    private Point3d Anchor(WidgetPart part)
        => part.Placed(Scope).Map(moved => moved * part.Primitives.Bind(static primitive => primitive.Places).Head.Map(place => place.Value(Scope)).IfNone(Point3d.Origin)).IfFail(Point3d.Origin);

    private IO<Unit> Moved(WidgetPart part, Point3d to, EditPhase phase)
        => part.Input switch {
            PartInput.Hold { Drag: var drag } => drag.Motions
                .Map((motion, index) => motion.Moved(Scope, Anchor(part), to).Bind(values => BoundComponents.Of(motion.By).Bind(codec => codec.Written(
                    motion.By, Limited(drag, drag.Motions.Take(index).Sum(static held => BoundComponents.Of(held.By).Map(static codec => codec.Count).IfFail(0)), values).ToArray(), phase))))
                .Traverse(static write => write).As()
                .Match(Succ: static writes => writes.Traverse(static write => write).As().Map(static _ => unit), Fail: IO.fail<Unit>),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry => unitIO,
        };

    private Seq<double> Limited(Drag drag, int offset, Seq<double> values)
        => values.Map((value, index) => drag.Limits.At(offset + index).Map(limit => double.Clamp(value, limit.Low.Value(Scope), double.Max(limit.Low.Value(Scope), limit.High.Value(Scope)))).IfNone(value));

    // --- [INPUT]

    private Option<WidgetPart> Hit(Line line)
        => Shown.Parts.Filter(static part => part.Input is not PartInput.Passive && part.Enabled)
            .Map(part => (Part: part, Distance: line.DistanceTo(Anchor(part), limitToFiniteSegment: false)))
            .Filter(static row => double.IsFinite(row.Distance))
            .Fold(Option<(WidgetPart Part, double Distance)>.None, static (best, row) => best.Exists(held => held.Distance <= row.Distance) ? best : Some(row))
            .Map(static row => row.Part);

    private bool Over(MouseState mouse)
        => Shown.Parts.Filter(static part => part.Input is not PartInput.Passive && part.Enabled)
            .Find(part => mouse.IsMouseOver(Anchor(part)))
            .Map(part => ignore(_hovered.Swap(_ => Some(part))).Return(ignore(_source.Hover.Swap(_ => part.Keyed))).Return(true))
            .IfNone(false);

    private Unit Left() => ignore(_hovered.Swap(static _ => None)).Return(ignore(_source.Hover.Swap(static _ => None)));

    private IO<Unit> Run(RhinoDoc doc, WidgetPart part)
        => (from pressed in _pressed.SwapIO(_ => Some(part))
            from ran in part.Input switch {
            PartInput.Press { Run: var edit } => edit.Ran(None, Anchor(part)),
            PartInput.Choose { Of: var bound, Value: var value } => IO.lift(BoundComponents.Of(bound).Bind(codec => codec.Written(bound, [value], EditPhase.Commit))).Bind(static write => write),
            PartInput.Hold { Drag: var drag } => Prompt.Of(part.Tooltip.IfNone(part.Input.Held.Map(static bound => bound.Name).IfNone(string.Empty)), new PointRequest {
                Guide = drag.Guide,
                Base = Some(drag.Base.Map(place => place.Value(Scope)).IfNone(Anchor(part))),
                Distance = drag.Distance,
                On = PickMoment.Release,
                SnapPoints = drag.SnapPoints,
                ConstructionPoints = drag.ConstructionPoints,
                Handlers = [PointHandler.MouseMove(move => Moved(part, move.Point, EditPhase.Preview))],
            }, pick => Moved(part, pick.Point, EditPhase.Commit)).Ask(doc),
            PartInput.Enclose { Members: var members } => Prompt.Of(part.Tooltip.IfNone(string.Empty), new WindowRequest(WindowShape.Rectangle), pick =>
                pick.At.Match(
                    Left: static _ => unitIO,
                    Right: area => pick.View.Map(view => Viewports.With(doc, view.Viewport, held => members
                        .Filter(member => area.Contains(System.Drawing.Point.Round(held.Viewport.WorldToClient(member.At.Value(Scope)))))
                        .Traverse(member => member.Flag.Write(EditPhase.Commit, true)).As().Map(static _ => unit))).IfNone(unitIO))).Ask(doc),
            PartInput.Carry { Drop: var drop, Onto: var onto } => Prompt.Of(part.Tooltip.IfNone(string.Empty), new ObjectRequest(onto), picked =>
                picked.Head.Map(on => drop.Ran(Some(on), on.SelectionPoint())).IfNone(unitIO)).Ask(doc),
                PartInput.Passive => unitIO,
            }
            select ran).Finally(_pressed.SwapIO(static _ => None).Map(static _ => unit));

    // --- [DRAWING]

    private BoundingBox Bounds
        => Shown.Parts.Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, part.Placed(Scope).Map(moved => new BoundingBox(part.Primitives.Bind(primitive => primitive.Places).Map(place => moved * place.Value(Scope)))).IfFail(BoundingBox.Empty)));

    private Unit Paint(DisplayPipeline pipeline)
        => Shown.Parts.Filter(part => part.Shown.ForAll(shown => shown.Value(Scope) > 0d)).Iter(part => part.Placed(Scope).Iter(moved => {
            WidgetStyle style = Styled(part);
            Color stroke = Colored(style.Stroke).IfNone(Color.Black);
            int width = (int)double.Max(1d, style.Width.Map(held => held.Value(Scope)).IfNone(1d) * style.WidthFactor.IfNone(1d));
            pipeline.PushModelTransform(moved);
            part.Primitives.Iter(primitive => Drawn(pipeline, primitive, style, stroke, width));
            pipeline.PopModelTransform();
        }));

    private WidgetStyle Styled(WidgetPart part) => Stated(part, WidgetStyleSheet.Base.Combine(Shown.StyleSheet)[part.Role, part.Series].Combine(part.Style));

    private WidgetStyle Stated(WidgetPart part, WidgetStyle style)
        => toSeq(WidgetStyleState.Items).Filter(state => Scope.In(part, state)).Fold(style with { States = [] }, (held, state) => held.Combine(style.States.Find(state).IfNone(WidgetStyle.Empty)));

    private Option<Color> Colored(Option<WidgetPaint> paint)
        => paint.Bind(held => held switch {
            WidgetPaint.Fixed { Color: var binding } => _current.Value.Palette(RhinoTheme.ViewportBackground).Bind(ground => RhinoTheme.Resolved(binding, _current.Value.Palette, ground, 0d)).ToOption().Map(RhinoTheme.ToColor),
            WidgetPaint.Hsv hsv => Some(RhinoTheme.ToColor(new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(hsv.Hue.Value(Scope)), hsv.Saturation.Value(Scope), hsv.Value.Value(Scope), hsv.Alpha.Value(Scope)))),
            WidgetPaint.Ramp { Stops: var stops } => stops.Head.Bind(stop => stop.Color.Match(Left: binding => Colored(Some<WidgetPaint>(binding)), Right: hsv => Colored(Some<WidgetPaint>(hsv)))),
            WidgetPaint.Shifted => None,
        });

    private Unit Drawn(DisplayPipeline pipeline, Primitive primitive, WidgetStyle style, Color stroke, int width)
        => primitive switch {
            Primitive.Geometry { Value: Curve curve } => fun(() => pipeline.DrawCurve(curve, stroke, width))(),
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => fun(() => pipeline.DrawPoint(point.Location, style.Point.IfNone(PointStyle.RoundControlPoint), (float)style.Extent.Map(held => held.Value(Scope)).IfNone(3d), stroke))(),
            Primitive.Geometry { Value: var geometry } => fun(() => pipeline.DrawBox(geometry.GetBoundingBox(accurate: false), stroke, width))(),
            Primitive.Path { Through: [var at] } or Primitive.Grip { At: var at } => fun(() => pipeline.DrawPoint(at.Value(Scope), style.Point.IfNone(PointStyle.RoundControlPoint), (float)style.Extent.Map(held => held.Value(Scope)).IfNone(3d), stroke))(),
            Primitive.Path { Through: var through, Closed: var closed } => fun(() => pipeline.DrawPolyline(closed ? through.Add(through[0]).Map(place => place.Value(Scope)) : through.Map(place => place.Value(Scope)), stroke, width))(),
            Primitive.Sector sector => fun(() => pipeline.DrawArc(new Arc(sector.Plane, sector.Outer.Value(Scope), new Interval(sector.From.Value(Scope), sector.To.Value(Scope))), stroke, width))(),
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => fun(() => pipeline.DrawPolyline(values.Map((value, index) => new Point3d(
                across.From.Value(Scope) + (across.To.Value(Scope) - across.From.Value(Scope)) * index / double.Max(1d, values.Count - 1d),
                along.From.Value(Scope) + (along.To.Value(Scope) - along.From.Value(Scope)) * value, 0d)), stroke, width))(),
            Primitive.Ruler { Rail: var rail } => rail.Shaped(Scope).Map(curve => fun(() => pipeline.DrawCurve(curve, stroke, width))()).IfFail(unit),
            Primitive.Shape { Unit: var placed } => fun(() => pipeline.DrawBox(new BoundingBox(new BoundingBox(-1d, -1d, -1d, 1d, 1d, 1d).GetCorners().Select(corner => placed * corner)), stroke, width))(),
            Primitive.Label { Readout: var readout, At: var at } => fun(() => pipeline.Draw2dText(Written(readout), Colored(style.Ink).IfNone(stroke), at.Value(Scope), middleJustified: true, (int)style.FontSize.Map(held => held.Value(Scope)).IfNone(12d)))(),
            Primitive.Object { Id: var id } => Optional(_document.Objects.FindId(id)).Map(found => fun(() => pipeline.DrawObject(found))()).IfNone(unit),
            Primitive.Built or Primitive.Image or CameraPicture => unit,
        };

    private string Written(Readout readout)
        => string.Concat(readout.Runs.Map(run => run switch {
            ReadoutRun.Text { Content: var content } => content,
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Measured { Quantity: var quantity } } => new QuantityFormat(CultureInfo.CurrentCulture).Write(quantity, value.Value(Scope)),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Named { Labels: var labels } } => labels.At((int)double.Round(value.Value(Scope))).IfNone(string.Empty),
            ReadoutRun.Value { Of: var value, Format: ReadoutFormat.Split { Pieces: var pieces } } => Pieced(value.Value(Scope), pieces),
            ReadoutRun.Displacement => string.Empty,
        }));

    private static string Pieced(double value, Seq<SplitPiece> pieces)
        => Joined(pieces.Fold((Text: string.Empty, Rest: double.Floor(value)), static (held, piece) => (
            Text: string.Concat(piece.Separator, ((long)(held.Rest % piece.Radix)).ToString(CultureInfo.CurrentCulture).PadLeft(piece.Padding, '0'), held.Text),
            Rest: double.Floor(held.Rest / piece.Radix))));

    private static string Joined((string Text, double Rest) held) => string.Concat(((long)held.Rest).ToString(CultureInfo.CurrentCulture), held.Text);

    // --- [OBJECTS]

    private sealed class PartControl(OverlayHost<TState> host)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Eto.Forms.Screen.DisplayBounds.Width, (int)Eto.Forms.Screen.DisplayBounds.Height)) {
    protected override void OnDraw(DrawEventArgs args)
        => ignore(host._source.Residence is Residence.Overlay { Views: { IsSome: true } views } && !views.Exists(shows => shows(args.Viewport.ParentView)) ? unit : host.Paint(args.Display));

    protected override bool IsMouseOver(MouseState mouse) => host.Over(mouse);

    protected override void OnMouseEnter(MouseState mouse) => Tooltip = host._hovered.Value.Bind(static part => part.Tooltip | part.Input.Held.Map(static bound => bound.Text)).IfNone(string.Empty);

    protected override void OnMouseLeave(MouseState mouse) => host.Left();

    protected override void OnMouseDown(MouseState mouse) => RunCommand(mouse);

    protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
        => host._hovered.Value.Match(
            Some: part => Session.Run(Commits.Commit(doc, part.Tooltip.IfNone(typeof(TState).Name), host.Run(doc, part)).Map(static _ => unit)).Match(Succ: static _ => Result.Success, Fail: static _ => Result.Failure),
            None: static () => Result.Nothing);
}

private sealed class AxisGrip(OverlayHost<TState> host, WidgetPart part, Vector3d axis) : DirectionGripUserInterfaceObject(host.Anchor(part), axis) {
    protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(host.Moved(part, newLocation, EditPhase.Preview)));

    protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
}

private sealed class TurnGrip(OverlayHost<TState> host, WidgetPart part, Motion.Rotate rotate) : RotationGripUserInterfaceObject(rotate.Plane, host.Anchor(part).DistanceTo(rotate.Plane.Origin)) {
    protected override void OnRotationDrag(double angle, MouseState mouse)
        => ignore(Session.Run(host.Moved(part, Transform.Rotation(angle, rotate.Plane.ZAxis, rotate.Plane.Origin) * host.Anchor(part), EditPhase.Preview)));

    protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
}

private sealed class PathGrip : GripUserInterfaceObject {
    private readonly OverlayHost<TState> _host;
    private readonly WidgetPart _part;

    public PathGrip(OverlayHost<TState> host, WidgetPart part, Motion.Along along) : base(host.Anchor(part)) {
        (_host, _part) = (host, part);
        along.Rail.Shaped(host.Scope).Iter(Constrain);
    }

    protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(_host.Moved(_part, newLocation, EditPhase.Preview)));

    protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
}

private sealed class FreeGrip : GripUserInterfaceObject {
    private readonly OverlayHost<TState> _host;
    private readonly WidgetPart _part;

    public FreeGrip(OverlayHost<TState> host, WidgetPart part, Drag drag) : base(host.Anchor(part)) {
        (_host, _part) = (host, part);
        ObjectSnapPermitted = drag.Guide.Permits.HasFlag(GuidePermits.ObjectSnap);
        SetSnapPoints(drag.SnapPoints);
    }

    protected override void OnDrag(Point3d newLocation, MouseState mouse) => ignore(Session.Run(_host.Moved(_part, newLocation, EditPhase.Preview)));

    protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
}
}
