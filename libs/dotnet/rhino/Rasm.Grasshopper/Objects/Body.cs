using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BodyFace(Func<(SizeF Minimum, SizeF Maximum)> Measure, Action<IDocumentObject, Context, Skin, Shade, RectangleF> Paint) {
    public Option<IResponsive> Responder { get; init; }
    public IO<Unit> Released { get; init; } = unitIO;
}

public sealed record Body(params Seq<Func<IDocumentObject, BodyFace>> Parts) {
    public bool Resizable { get; init; } = true;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BodyLayout {
    private sealed record Layout(SizeF Minimum, SizeF Maximum, SizeF Size, Seq<(BodyFace Face, RectangleF Box)> Slots);

    private const string SizeKey = "Attr.Size";
    private readonly IAttributes _attributes;
    private readonly Body _body;
    private readonly Func<RectangleF> _capsule;
    private Lazy<Seq<BodyFace>> _faces;
    private Lazy<Layout> _layout;
    private Option<Responses> _focused;
    private Option<Responses> _captured;
    private Option<Responses> _hovered;

    public BodyLayout(IAttributes attributes, Body body, Responses responder, Func<RectangleF> capsule) {
        (_attributes, _body, _capsule) = (attributes, body, capsule);
        _faces = new(Faces);
        _layout = new(Measure);
        _ = body.Resizable ? CanvasDrag.Attach(responder, static () => Optional(Editor.Instance?.Canvas), Resizing) : unit;
        Respond(responder);
        _ = Optional(attributes.Owner as DocumentObject).Iter(owner => ignore(Session.Run((
            from released in Scopes.Released(Release)
            from changed in HostEvent.Of<ObjectDocumentEventArgs>(handler => owner.DocumentChanged += handler, handler => owner.DocumentChanged -= handler)
                .Within(_ => Release)
            select unit).Scoped())));
    }

    private Seq<BodyFace> Faces() => _body.Parts.Map(face => face(_attributes.Owner)).Strict();

    private IO<Unit> Release
        => IO.lift(() => {
            Seq<BodyFace> prior = _faces.IsValueCreated ? _faces.Value : [];
            _faces = new(Faces);
            Invalidate();
            Focus(None);
            Hover(None);
            _captured = None;
            return prior;
        }).Bind(prior => Calls.Each(prior.Map(static face => face.Released)).Map(unit));

    // --- [LAYOUT]

    internal void Invalidate() => _layout = new(Measure);

    internal SizeF Size => _layout.Value.Size;

    internal void Resize(SizeF value) {
        Layout layout = _layout.Value;
        _attributes.Owner.CustomValues.Set(SizeKey, SizeF.Max(layout.Minimum, SizeF.Min(value, layout.Maximum)).Round());
        Invalidate();
        _attributes.InvalidateLayout();
    }

    internal RectangleF Bounds {
        get {
            RectangleF capsule = _capsule();
            SizeF size = Size;
            return new RectangleF(new PointF(capsule.Center.X - size.Width / 2f, capsule.Bottom + StandardLayout.IconPadding), size);
        }
    }

    private Layout Measure() {
        static SizeF Stack(SizeF above, SizeF below) => new(float.Max(above.Width, below.Width), float.Min(float.MaxValue, above.Height + below.Height));

        Seq<(BodyFace Face, SizeF Min, SizeF Max)> measured = _faces.Value.Map(static face => {
            (SizeF minimum, SizeF maximum) = face.Measure();
            return (face, SizeF.Max(SizeF.Empty, minimum), SizeF.Max(SizeF.Empty, SizeF.Max(minimum, maximum)));
        }).Strict();
        (SizeF min, SizeF max) = measured.Fold((Min: SizeF.Empty, Max: SizeF.Empty),
            static (held, row) => (Stack(held.Min, row.Min), Stack(held.Max, row.Max)));
        SizeF requested = _attributes.Owner.CustomValues.Get(SizeKey, new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight));
        SizeF size = SizeF.Max(min, SizeF.Min(requested, max));
        Seq<(int Index, float Floor, float Ceiling, double Weight)> rows = measured.Map(static (row, index) => (
            Index: index, Floor: row.Min.Height, Ceiling: row.Max.Height, Weight: row.Min.Height > 0f ? (double)row.Min.Height : 1d)).Strict();
        Seq<(int Index, float Floor, float Ceiling, double Weight)> ordered = toSeq(rows.OrderBy(static row => (row.Ceiling - row.Floor) / row.Weight)).Strict();
        Seq<(double Space, double Weight)> available = ordered.Scan((Space: (double)size.Height - min.Height, Weight: rows.Sum(static row => row.Weight)),
            static (left, row) => (left.Space - double.Min(row.Ceiling - row.Floor, left.Space * row.Weight / left.Weight), left.Weight - row.Weight));
        Seq<float> heights = toSeq(ordered.Zip(available)
            .OrderBy(static pair => pair.First.Index)
            .Select(static pair => (float)double.Min(pair.First.Ceiling, pair.First.Floor + pair.Second.Space * pair.First.Weight / pair.Second.Weight))).Strict();
        Seq<(BodyFace Face, RectangleF Box)> slots = measured.Zip(heights.Zip(heights.Scan(0f, static (top, height) => top + height))).Map(row => {
            float width = float.Min(row.First.Max.Width, size.Width);
            return (row.First.Face, new RectangleF((size.Width - width) / 2f, row.Second.Second, width, row.Second.First));
        }).Strict();
        return new Layout(min, max, size, slots);
    }

    internal void Draw(Context context, Skin skin) {
        IDocumentObject owner = _attributes.Owner;
        Shade shade = skin.Shades[owner];
        RectangleF box = Bounds;
        _ = _layout.Value.Slots.Iter(row => ignore(Session.Run(IO.lift(() => row.Face.Paint(owner, context, skin, shade, row.Box.Move(box.Left, box.Top))))));
    }

    // --- [RESPONSES]

    private Option<Responses> Inside(PointF point) {
        RectangleF box = Bounds;
        PointF local = new(point.X - box.Left, point.Y - box.Top);
        return _layout.Value.Slots.Find(row => row.Box.Contains(local)).Bind(static row => row.Face.Responder).Map(static held => held.Responder);
    }

    private void Focus(Option<Responses> next) {
        _ = _focused.Filter(prior => next.ForAll(target => target != prior)).Iter(static prior => prior.HasFocus = false);
        _focused = next;
        _ = next.Iter(static target => target.HasFocus = true);
    }

    private void Hover(Option<Responses> next) {
        _ = _hovered.Filter(prior => next.ForAll(target => target != prior)).Iter(static prior => prior.MouseLeave());
        _hovered = next;
    }

    private void Respond(Responses responder) {
        Func<ResponseMouseArgs, Response> Pointed(Func<Responses, ResponseMouseArgs, Response> send)
            => args => (_captured || Inside(args.ContentLocation)).Map(target => send(target, args)).IfNone(Response.Ignored);

        Response Pressed(ResponseMouseArgs args, Func<Responses, ResponseMouseArgs, Response> send) {
            Option<Responses> target = _captured || Inside(args.ContentLocation);
            Focus(target);
            Response response = target.Map(held => send(held, args)).IfNone(Response.Ignored);
            _captured = response is Response.Capture or Response.Handled ? target : None;
            return response;
        }

        responder.MouseDownHook += args => Pressed(args, static (target, held) => target.MouseDown(held));
        responder.MouseDoubleClickHook += args => Pressed(args, static (target, held) => target.MouseDoubleClick(held));
        responder.MouseUpHook += args => {
            Option<Responses> target = _captured || Inside(args.ContentLocation);
            _captured = None;
            return target.Map(held => held.MouseUp(args)).IfNone(Response.Ignored);
        };
        responder.MouseSingleClickHook += Pointed(static (target, args) => target.MouseSingleClick(args));
        responder.MouseWheelHook += Pointed(static (target, args) => target.MouseWheel(args));
        responder.MouseDragHook += Pointed(static (target, args) => target.MouseDrag(args));
        responder.MouseOverHook += args => {
            Hover(Inside(args.ContentLocation));
            _ = _hovered.Iter(target => target.MouseOver(args));
        };
        responder.MouseLeaveHook += () => Hover(None);
        responder.KeyDownHook += args => _focused.Map(held => held.KeyDown(args)).IfNone(Response.Ignored);
        responder.KeyUpHook += args => _focused.Map(held => held.KeyUp(args)).IfNone(Response.Ignored);
        responder.TextInputHook += args => _focused.Map(held => held.TextInput(args)).IfNone(Response.Ignored);
        responder.RotationHook += args => (Inside(args.ContentLocation) || _focused).Map(held => held.Rotation(args)).IfNone(Response.Ignored);
        responder.GotFocus += (_, _) => Focus(_focused);
        responder.LostFocus += (_, _) => {
            _captured = None;
            _ = _focused.Iter(static held => held.HasFocus = false);
        };
    }

    internal Option<Cursor> CursorAt(PointF point) {
        Layout layout = _layout.Value;
        RectangleF bounds = Bounds;
        return _body.Resizable && bounds.Contains(point, 0.5f)
            ? Optional(new ResizingFrame(bounds, layout.Minimum, layout.Maximum).CursorAt(point, CanvasDrag.Bands(layout.Minimum, layout.Maximum)))
            : None;
    }

    private Option<CanvasDrag> Resizing(PointF point)
        => Optional(_attributes.Owner.Document).Filter(_ => Bounds.Contains(point, 0.5f)).Bind(document => {
            Layout layout = _layout.Value;
            IDocumentObject owner = _attributes.Owner;
            ResizingFrame frame = new(Bounds, layout.Minimum, layout.Maximum, SnappingConstraints.CreateFromDocument(document, owner.InstanceId), SnappingSettings.Current);
            return Conversions.Present(frame.Begin(point, CanvasDrag.Bands(layout.Minimum, layout.Maximum)), unit).Map(_ => {
                ResizeAction undo = new(owner);
                return new CanvasDrag(
                    location => IO.lift(() => { frame.Continue(location); Resize(frame.Resized.Size); }),
                    IO.lift(() => Resize(undo.Size))) {
                    Commit = IO.lift(() => owner.AddUndoRecord(new VerbNoun("Resize", owner.Nomen.Name), undo)),
                };
            });
        });
}

internal sealed class BodyAttributes : IAttributes, IResponsive, IResizableAttributes, ICursorAwareAttributes {
    private readonly IAttributes _inner;
    private readonly BodyLayout _body;

    public BodyAttributes(IAttributes inner, Body body) {
        _inner = inner;
        Responder = (inner as IResponsive)?.Responder ?? new ResponseHooks();
        _body = new(this, body, Responder, () => inner.Bounds);
    }

    public Responses Responder { get; }

    public IDocumentObject Owner => _inner.Owner;

    PointF IAttributes.Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }

    PointF IResizableAttributes.Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }

    public RectangleF Bounds => RectangleF.Union(_inner.Bounds, _body.Bounds);

    public RectangleF AggregateBounds => RectangleF.Union(_inner.AggregateBounds, _body.Bounds);

    public bool Snappable => _inner.Snappable;

    SizeF IResizableAttributes.Size { get => _body.Size; set => _body.Resize(value); }

    public void Move(float dx, float dy) => _inner.Move(dx, dy);

    public bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || _inner.IsCoincident(point);

    public bool Intersects(RectangleF box) => box.Intersects(_body.Bounds) || _inner.Intersects(box);

    public bool IsContained(RectangleF box) => box.Contains(_body.Bounds) && (_inner.Bounds.IsEmpty || _inner.IsContained(box));

    public bool ShowTooltipAt(PointF point) => !_body.Bounds.Contains(point) && _inner.ShowTooltipAt(point);

    public bool HandleDoubleClick(PointF point) => !_body.Bounds.Contains(point) && _inner.HandleDoubleClick(point);

    public void Layout(Shape shape) {
        _body.Invalidate();
        _inner.Layout(shape);
    }

    public void InvalidateLayout() {
        _body.Invalidate();
        _inner.InvalidateLayout();
    }

    public void InvalidateDisplay() => _inner.InvalidateDisplay();

    public void Draw(Context context, Skin skin) {
        _inner.Draw(context, skin);
        _body.Draw(context, skin);
    }

    public Cursor? CursorAt(PointF point) => _body.CursorAt(point).ValueUnsafe() ?? (_inner as ICursorAwareAttributes)?.CursorAt(point);
}

internal sealed class VariableBodyAttributes : ComponentAttributes, IResizableAttributes, ICursorAwareAttributes {
    private readonly BodyLayout _body;
    private RectangleF _capsule;

    public VariableBodyAttributes(Component owner, Body body) : base(owner) => _body = new(this, body, Responder, () => _capsule);

    SizeF IResizableAttributes.Size { get => _body.Size; set => _body.Resize(value); }

    protected override void LayoutBounds(Shape shape) {
        base.LayoutBounds(shape);
        _capsule = Bounds;
        _body.Invalidate();
        Bounds = RectangleF.Union(_capsule, _body.Bounds);
    }

    protected override void PivotMoved(PointF oldPivot, PointF newPivot) {
        base.PivotMoved(oldPivot, newPivot);
        _capsule.Offset(newPivot - oldPivot);
    }

    public override bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || base.IsCoincident(point);

    public override void Draw(Context context, Skin skin) {
        base.Draw(context, skin);
        _body.Draw(context, skin);
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) => _body.CursorAt(point).ValueUnsafe();
}
