using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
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
    public Func<PointF, Cursor?> CursorAt { get; init; } = static _ => null;
    public Func<PointF, bool> ShowTooltipAt { get; init; } = static _ => false;
    public IO<Unit> Released { get; init; } = unitIO;
}

public sealed record Body(params Seq<Func<IDocumentObject, BodyFace>> Parts) {
    public bool Resizable { get; init; } = true;
    public Option<SizeF> InitialSize { get; init; }

    public Body Then(Body next) => new(Parts + next.Parts) {
        Resizable = Resizable && next.Resizable,
        InitialSize = InitialSize || next.InitialSize,
    };

    internal static Option<Body> Compose(Option<Body> before, Option<Body> after)
        => before.Map(body => after.Fold(body, static (first, next) => first.Then(next))) || after;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BodyLayout {
    private sealed record Layout(SizeF Minimum, SizeF Maximum, SizeF Size, Seq<(BodyFace Face, RectangleF Box)> Slots);

    private const string SizeKey = "Attr.Size";
    private readonly IAttributes _attributes;
    private readonly Body _body;
    private readonly Func<RectangleF> _capsule;
    private readonly Func<Response>? _cancelResize;
    private Lazy<Seq<BodyFace>> _faces;
    private Lazy<Layout> _layout;
    private Option<Responses> _focused;
    private Option<(Responses Target, MouseButtons Buttons)> _captured;
    private Option<Responses> _hovered;
    private Option<SizeF> _preview;
    private Canvas? _canvas;

    public BodyLayout(IAttributes attributes, Body body, Responses responder, Func<RectangleF> capsule) {
        (_attributes, _body, _capsule) = (attributes, body, capsule);
        _faces = new(Faces);
        _layout = new(Measure);
        _cancelResize = body.Resizable ? CanvasDrag.Capture(responder, () => _canvas, args => Resizing(args.ContentLocation)).Cancel : null;
        Respond(responder);
        IDocumentObject owner = attributes.Owner;
        _ = Session.Run((
            from released in Scopes.Released(Release)
            from changed in HostEvent.Of<ObjectDocumentEventArgs>(handler => owner.DocumentChanged += handler, handler => owner.DocumentChanged -= handler)
                .Within(_ => Release)
            select unit).Scoped());
    }

    private Seq<BodyFace> Faces() => _body.Parts.Map(face => face(_attributes.Owner)).Strict().Map(WithRedraw).Strict();

    private BodyFace WithRedraw(BodyFace face) => face.Responder.Map(held => {
        Responses response = held.Responder;
        void Redraw(object? sender, EventArgs e) => _canvas?.ScheduleRedraw();
        response.RedrawRequired += Redraw;
        return face with { Released = IO.lift(() => { response.RedrawRequired -= Redraw; }) >> face.Released };
    }).IfNone(face);

    private IO<Unit> Release
        => IO.lift(() => {
            Seq<BodyFace> prior = _faces.IsValueCreated ? _faces.Value : [];
            if (_canvas is null) LoseFocus();
            Observe(null);
            _faces = new(Faces);
            Invalidate();
            return prior;
        }).Bind(prior => Calls.Each(prior.Map(static face => face.Released)).Map(unit));

    // --- [LAYOUT]

    internal void Invalidate() => _layout = new(Measure);

    internal SizeF Size => _layout.Value.Size;

    internal void Resize(SizeF value) {
        Layout layout = _layout.Value;
        _attributes.Owner.CustomValues.Set(SizeKey, Fit(value.Round(), layout.Minimum, layout.Maximum));
        InvalidateOwner();
    }

    private void InvalidateOwner() {
        Invalidate();
        _attributes.Owner.OnLayoutChanged();
    }

    internal RectangleF Bounds {
        get {
            RectangleF capsule = _capsule();
            SizeF size = Size;
            float baseline = _attributes.Owner is IPinCushion { Pins: { BelowCount: > 0 } pins }
                ? pins.Below.Last().PinAttributes.Bounds.Bottom : capsule.Bottom;
            return new RectangleF(new PointF(capsule.Center.X - size.Width / 2f, baseline + StandardLayout.IconPadding), size);
        }
    }

    private static SizeF Fit(SizeF size, SizeF minimum, SizeF maximum)
        => SizeF.Max(minimum, SizeF.Min(size, maximum));

    private Layout Measure() {
        static SizeF Stack(SizeF above, SizeF below) => new(float.Max(above.Width, below.Width), (float)double.Min(float.MaxValue, (double)above.Height + below.Height));
        static float Extent(float value) => value > 0f ? float.Min(value, float.MaxValue) : 0f;

        Seq<(BodyFace Face, SizeF Min, SizeF Max)> measured = _faces.Value.Map(static face => {
            (SizeF minimum, SizeF maximum) = face.Measure();
            SizeF floor = new(Extent(minimum.Width), Extent(minimum.Height));
            SizeF ceiling = new(Extent(maximum.Width), Extent(maximum.Height));
            return (face, floor, SizeF.Max(floor, ceiling));
        }).Strict();
        (SizeF min, SizeF max) = measured.Fold((Min: SizeF.Empty, Max: SizeF.Empty),
            static (held, row) => (Stack(held.Min, row.Min), Stack(held.Max, row.Max)));
        SizeF requested = _preview.IfNone(() => _attributes.Owner.CustomValues.Get(SizeKey,
            _body.InitialSize.IfNone(new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight))));
        SizeF size = Fit(new SizeF(Extent(requested.Width), Extent(requested.Height)), min, max);
        Seq<(int Index, float Floor, float Ceiling, double Weight)> rows = measured.Map(static (row, index) => (
            Index: index, Floor: row.Min.Height, Ceiling: row.Max.Height, Weight: row.Min.Height > 0f ? (double)row.Min.Height : 1d)).Strict();
        Seq<(int Index, float Floor, float Ceiling, double Weight)> ordered = toSeq(rows.OrderBy(static row => (row.Ceiling - row.Floor) / row.Weight)).Strict();
        Seq<(double Space, double Weight)> available = ordered.Scan((Space: (double)size.Height - min.Height, Weight: rows.Sum(static row => row.Weight)),
            static (left, row) => (double.Max(0d, left.Space - double.Min(row.Ceiling - row.Floor, left.Space * row.Weight / left.Weight)), left.Weight - row.Weight));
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
        if (context.Control is Canvas canvas && canvas.Document == _attributes.Owner.Document) Observe(canvas);

        IDocumentObject owner = _attributes.Owner;
        Shade shade = skin.Shades[owner];
        RectangleF box = Bounds;
        _ = _layout.Value.Slots.Iter(row => {
            RectangleF region = row.Box.Move(box.Left, box.Top);
            if (region.Width > 0f && region.Height > 0f && context.Graphics.IsVisible(region))
                _ = Session.Run(IO.lift(() => row.Face.Paint(owner, context, skin, shade, region)));
        });
    }

    // --- [RESPONSES]

    private void Observe(Canvas? canvas) {
        if (ReferenceEquals(_canvas, canvas)) return;
        if (_canvas is { } prior) {
            LoseFocus();
            prior.DocumentChanged -= CanvasChanged;
            prior.LostFocus -= CanvasFocusLost;
        }

        _canvas = canvas;
        if (canvas is not null) {
            canvas.DocumentChanged += CanvasChanged;
            canvas.LostFocus += CanvasFocusLost;
        }
    }

    private void CanvasChanged(object? sender, EventArgs e) {
        if (_canvas?.Document == _attributes.Owner.Document) return;
        Observe(null);
    }

    private void CanvasFocusLost(object? sender, EventArgs e) => LoseFocus();

    private void LoseFocus() {
        _cancelResize?.Invoke();
        _captured = None;
        Focus(None);
        Hover(None);
        if (_attributes is IResponsive target) _canvas?.PopFocus(target);
    }

    private Option<(BodyFace Face, PointF Local)> Hit(PointF point) {
        RectangleF box = Bounds;
        PointF local = new(point.X - box.Left, point.Y - box.Top);
        return _layout.Value.Slots.Find(row => row.Box.Width > 0f && row.Box.Height > 0f && row.Box.Contains(local))
            .Map(row => (row.Face, new PointF(local.X - row.Box.Left, local.Y - row.Box.Top)));
    }

    internal bool ShowTooltipAt(PointF point) => Hit(point).Exists(static hit => hit.Face.ShowTooltipAt(hit.Local));

    private Option<Responses> Inside(PointF point) => Hit(point).Bind(static row => row.Face.Responder).Map(static held => held.Responder);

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
            => args => (_captured.Map(static held => held.Target) || Inside(args.ContentLocation)).Map(target => send(target, args)).IfNone(Response.Ignored);

        Response Pressed(ResponseMouseArgs args, Func<Responses, ResponseMouseArgs, Response> send) {
            if (_captured.IsSome) return Response.Handled;
            Option<Responses> target = Inside(args.ContentLocation);
            bool wasFocused = responder.HasFocus;
            Response response = target.Map(held => send(held, args)).IfNone(Response.Ignored);
            _captured = response is Response.Capture ? target.Map(held => (held, args.Buttons)) : None;
            Focus(response is Response.Capture or Response.Handled ? target : None);
            return response is Response.Ignored && wasFocused ? Response.Release : response;
        }

        responder.MouseDownHook += args => Pressed(args, static (target, held) => target.MouseDown(held));
        responder.MouseDoubleClickHook += args => Pressed(args, static (target, held) => target.MouseDoubleClick(held));
        responder.MouseUpHook += args => _captured.Match(held => {
            if (args.Buttons != MouseButtons.None && (args.Buttons & held.Buttons) == MouseButtons.None) return Response.Handled;
            _captured = None;
            Response release = held.Target.MouseUp(args);
            return release is Response.Ignored ? Response.Release : release;
        }, () => Inside(args.ContentLocation).Map(target => target.MouseUp(args)).IfNone(Response.Ignored));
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
            Focus(None);
            Hover(None);
        };
    }

    internal Option<Cursor> CursorAt(PointF point) {
        Layout layout = _layout.Value;
        RectangleF bounds = Bounds;
        return (_body.Resizable && point.Y > bounds.Top && bounds.Contains(point)
            ? Optional(new ResizingFrame(bounds, layout.Minimum, layout.Maximum).CursorAt(point, Bands(layout)))
            : None) || Hit(point).Bind(static hit => Optional(hit.Face.CursorAt(hit.Local)));
    }

    private Padding Bands(Layout layout) {
        Padding bands = CanvasDrag.Bands(layout.Minimum, layout.Maximum, _canvas?.Projection.Zoom ?? 1f);
        return new Padding(bands.Left, 0, bands.Right, bands.Bottom);
    }

    private Option<CanvasDrag> Resizing(PointF point)
        => Optional(_attributes.Owner.Document).Filter(_ => point.Y > Bounds.Top && Bounds.Contains(point)).Bind(document => {
            Layout layout = _layout.Value;
            IDocumentObject owner = _attributes.Owner;
            SizeF EdgeLimits(SizeF size) => new(float.Lerp(layout.Size.Width, size.Width, 0.5f), size.Height);
            Option<CanvasSnap> snapping = Optional(_canvas).Filter(canvas => canvas.Document == document)
                .Bind(canvas => CanvasSnap.For(canvas, owner.InstanceId));
            ResizingFrame frame = new(Bounds, EdgeLimits(layout.Minimum), EdgeLimits(layout.Maximum));
            return Conversions.Present(frame.Begin(point, Bands(layout)), unit).Map(_ => {
                Focus(None);
                ResizeAction undo = new(owner);
                void Preview(Option<SizeF> next) {
                    if (_preview == next) return;
                    _preview = next;
                    InvalidateOwner();
                }

                return new CanvasDrag(
                    sample => IO.lift(() => {
                        SizeF size = CanvasDrag.Resized(snapping, frame, point, sample.ContentLocation, sample.Modifiers).Size;
                        SizeF desired = Fit(new SizeF(size.Width + (size.Width - layout.Size.Width), size.Height).Round(), layout.Minimum, layout.Maximum);
                        Preview(Conversions.Present(desired != layout.Size, desired));
                    }),
                    IO.lift(() => Preview(None))) {
                    Commit = IO.lift(() => {
                        if (_preview.IsNone) return;
                        SizeF size = Size;
                        Preview(None);
                        if (size == undo.Size || !ReferenceEquals(owner.Document, document) || Size != undo.Size) return;
                        Resize(size);
                        owner.AddUndoRecord(new VerbNoun("Resize", owner.Nomen.Name), undo);
                    }),
                };
            });
        });
}

internal sealed class BodyAttributes : IAttributes, IResponsive, IResizableAttributes, ICursorAwareAttributes {
    private readonly IAttributes _inner;
    private readonly BodyLayout _body;
    private bool _layingOut;

    public BodyAttributes(IAttributes inner, Body body) {
        _inner = inner;
        Responder = (inner as IResponsive)?.Responder ?? new ResponseHooks();
        _body = new(this, body, Responder, () => inner.Bounds);
    }

    public Responses Responder { get; }

    public IDocumentObject Owner => _inner.Owner;

    PointF IAttributes.Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }

    PointF IResizableAttributes.Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }

    public RectangleF Bounds => _layingOut ? _inner.Bounds : RectangleF.Union(_inner.Bounds, _body.Bounds);

    public RectangleF AggregateBounds => _layingOut ? _inner.AggregateBounds : RectangleF.Union(_inner.AggregateBounds, _body.Bounds);

    public bool Snappable => _inner.Snappable;

    SizeF IResizableAttributes.Size { get => _body.Size; set => _body.Resize(value); }

    public void Move(float dx, float dy) => _inner.Move(dx, dy);

    public bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || _inner.IsCoincident(point);

    public bool Intersects(RectangleF box) => box.Intersects(_body.Bounds) || _inner.Intersects(box);

    public bool IsContained(RectangleF box) => box.Contains(_body.Bounds) && (_inner.Bounds.IsEmpty || _inner.IsContained(box));

    public bool ShowTooltipAt(PointF point) => _body.Bounds.Contains(point) ? _body.ShowTooltipAt(point) : _inner.ShowTooltipAt(point);

    public bool HandleDoubleClick(PointF point) => !_body.Bounds.Contains(point) && _inner.HandleDoubleClick(point);

    public void Layout(Shape shape) {
        _layingOut = true;
        try {
            _inner.Layout(shape);
        } finally {
            _layingOut = false;
        }
    }

    public void InvalidateLayout() {
        _body.Invalidate();
        _inner.InvalidateLayout();
    }

    public void InvalidateDisplay() => _inner.InvalidateDisplay();

    public void Draw(Context context, Skin skin) {
        _layingOut = true;
        try {
            _inner.Draw(context, skin);
        } finally {
            _layingOut = false;
        }

        _body.Draw(context, skin);
    }

    public Cursor? CursorAt(PointF point) => _body.CursorAt(point).ValueUnsafe() ?? (_inner as ICursorAwareAttributes)?.CursorAt(point);
}

internal sealed class VariableBodyAttributes : ComponentAttributes, IAttributes, IResizableAttributes, ICursorAwareAttributes {
    private readonly BodyLayout _body;
    private bool _layingOut;

    public VariableBodyAttributes(Component owner, Body body) : base(owner) => _body = new(this, body, Responder, () => Bounds);

    SizeF IResizableAttributes.Size { get => _body.Size; set => _body.Resize(value); }

    RectangleF IAttributes.Bounds => _layingOut ? Bounds : RectangleF.Union(Bounds, _body.Bounds);

    public override void Layout(Shape shape) {
        _layingOut = true;
        try {
            base.Layout(shape);
        } finally {
            _layingOut = false;
        }
    }

    public override void InvalidateLayout() {
        _body?.Invalidate();
        base.InvalidateLayout();
    }

    public override bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || base.IsCoincident(point);

    public override bool Intersects(RectangleF box) => box.Intersects(_body.Bounds) || base.Intersects(box);

    public override bool IsContained(RectangleF box) => box.Contains(_body.Bounds) && base.IsContained(box);

    public override bool ShowTooltipAt(PointF point) => _body.Bounds.Contains(point) ? _body.ShowTooltipAt(point) : base.ShowTooltipAt(point);

    public override bool HandleDoubleClick(PointF point) => !_body.Bounds.Contains(point) && base.HandleDoubleClick(point);

    public override void Draw(Context context, Skin skin) {
        base.Draw(context, skin);
        _body.Draw(context, skin);
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) => _body.CursorAt(point).ValueUnsafe();
}
