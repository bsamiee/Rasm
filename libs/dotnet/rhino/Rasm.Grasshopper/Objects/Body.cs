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
using Rasm.RhinoCommon.Documents;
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
    private readonly Ref<Option<Owned<Unit>>> _watch = Ref(Option<Owned<Unit>>.None);
    private readonly Option<EnvIO> _scope;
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
        _ = Respond(responder);
        IDocumentObject owner = attributes.Owner;
        _scope = Session.Run((
            from scope in IO.env
            from released in Scopes.Released(Release)
            from changed in HostEvent.Of<ObjectDocumentEventArgs>(handler => owner.DocumentChanged += handler, handler => owner.DocumentChanged -= handler)
                .Within(_ => Release)
            select scope).Scoped()).ToOption();
    }

    private Seq<BodyFace> Faces() => _body.Parts.Map(face => face(_attributes.Owner)).Strict().Map(Redrawn).Strict();

    private BodyFace Redrawn(BodyFace face) => face.Responder.Match(Some: held => Redrawing(face, held.Responder), None: () => face);

    private BodyFace Redrawing(BodyFace face, Responses response) {
        void Redraw(object? sender, EventArgs e) => _canvas?.ScheduleRedraw();
        response.RedrawRequired += Redraw;
        return face with { Released = IO.lift(() => { response.RedrawRequired -= Redraw; }) >> face.Released };
    }

    private IO<Unit> Release
        => from unwatched in Scopes.Clear(_watch)
           from blurred in IO.lift(LoseFocus)
           from prior in IO.lift(Refaced)
           from released in Calls.Each(prior.Map(static face => face.Released))
           select unit;

    private Seq<BodyFace> Refaced() {
        Seq<BodyFace> prior = _faces.IsValueCreated ? _faces.Value : [];
        _faces = new(Faces);
        _ = Invalidate();
        return prior;
    }

    // --- [LAYOUT]

    internal Unit Invalidate() {
        _layout = new(Measure);
        return unit;
    }

    internal SizeF Size => _layout.Value.Size;

    internal Unit Resize(SizeF value) {
        Layout layout = _layout.Value;
        _attributes.Owner.CustomValues.Set(SizeKey, Fit(value.Round(), layout.Minimum, layout.Maximum));
        return InvalidateOwner();
    }

    private Unit InvalidateOwner() {
        _ = Invalidate();
        _attributes.Owner.OnLayoutChanged();
        return unit;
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
        Seq<(BodyFace Face, RectangleF Box)> slots = measured.Zip(heights.Zip(heights.Scan(0f, static (top, height) => top + height)))
            .Map(row => (row.First.Face, Slot(row.First.Max.Width, size.Width, row.Second.Second, row.Second.First))).Strict();
        return new Layout(min, max, size, slots);
    }

    private static RectangleF Slot(float widest, float width, float top, float height)
        => new((width - float.Min(widest, width)) / 2f, top, float.Min(widest, width), height);

    internal Unit Draw(Context context, Skin skin) {
        IDocumentObject owner = _attributes.Owner;
        _ = context.Control switch {
            Canvas canvas when !ReferenceEquals(canvas, _canvas) && canvas.Document == owner.Document => ignore(Session.Run(Watched(canvas).Scoped(_scope))),
            _ => unit,
        };
        Shade shade = skin.Shades[owner];
        RectangleF box = Bounds;
        return _layout.Value.Slots.Map(row => (row.Face, Region: row.Box.Move(box.Left, box.Top)))
            .Filter(row => row.Region.Width > 0f && row.Region.Height > 0f && context.Graphics.IsVisible(row.Region))
            .Iter(row => ignore(Session.Run(IO.lift(() => row.Face.Paint(owner, context, skin, shade, row.Region)))));
    }

    // --- [RESPONSES]

    private IO<Unit> Watched(Canvas canvas)
        => Scopes.Clear(_watch) >> Scopes.Replace(_watch,
            from bound in IO.lift(() => { _canvas = canvas; })
            from released in Scopes.Released(IO.lift(LoseFocus) >> IO.lift(() => { _canvas = null; }))
            from moved in CanvasEvents.DocumentChanged(canvas)
                .Choose(_ => Conversions.Present(canvas.Document != _attributes.Owner.Document, unit))
                .Subscribe(_ => ignore(Session.Run(Scopes.Clear(_watch))))
            from lost in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler)
                .Subscribe(_ => LoseFocus())
            select unit);

    private Unit LoseFocus() {
        _ = _cancelResize?.Invoke();
        _ = Blurred();
        return (_attributes, _canvas) switch {
            (IResponsive target, { } canvas) => fun(() => { canvas.PopFocus(target); })(),
            _ => unit,
        };
    }

    private Unit Blurred() {
        _captured = None;
        _ = Focus(None);
        _ = Hover(None);
        return unit;
    }

    private Option<(BodyFace Face, PointF Local)> Hit(PointF point) {
        RectangleF box = Bounds;
        PointF local = new(point.X - box.Left, point.Y - box.Top);
        return _layout.Value.Slots.Find(row => row.Box.Width > 0f && row.Box.Height > 0f && row.Box.Contains(local))
            .Map(row => (row.Face, new PointF(local.X - row.Box.Left, local.Y - row.Box.Top)));
    }

    internal bool ShowTooltipAt(PointF point) => Hit(point).Exists(static hit => hit.Face.ShowTooltipAt(hit.Local));

    private Option<Responses> Inside(PointF point) => Hit(point).Bind(static row => row.Face.Responder).Map(static held => held.Responder);

    private Unit Focus(Option<Responses> next) {
        _ = _focused.Filter(prior => next.ForAll(target => target != prior)).Iter(static prior => prior.HasFocus = false);
        _focused = next;
        return next.Iter(static target => target.HasFocus = true);
    }

    private Option<Responses> Hover(Option<Responses> next) {
        _ = _hovered.Filter(prior => next.ForAll(target => target != prior)).Iter(static prior => prior.MouseLeave());
        _hovered = next;
        return next;
    }

    private Unit Respond(Responses responder) {
        Func<ResponseMouseArgs, Response> Pointed(Func<Responses, ResponseMouseArgs, Response> send)
            => args => (_captured.Map(static held => held.Target) || Inside(args.ContentLocation)).Map(target => send(target, args)).IfNone(Response.Ignored);

        Response Pressed(ResponseMouseArgs args, Func<Responses, ResponseMouseArgs, Response> send)
            => _captured.IsSome ? Response.Handled : Grabbed(Inside(args.ContentLocation), responder.HasFocus, target => send(target, args), args.Buttons);

        responder.MouseDownHook += args => Pressed(args, static (target, held) => target.MouseDown(held));
        responder.MouseDoubleClickHook += args => Pressed(args, static (target, held) => target.MouseDoubleClick(held));
        responder.MouseUpHook += args => _captured.Match(
            Some: held => args.Buttons != MouseButtons.None && (args.Buttons & held.Buttons) == MouseButtons.None ? Response.Handled : Ended(held.Target, args),
            None: () => Inside(args.ContentLocation).Map(target => target.MouseUp(args)).IfNone(Response.Ignored));
        responder.MouseSingleClickHook += Pointed(static (target, args) => target.MouseSingleClick(args));
        responder.MouseWheelHook += Pointed(static (target, args) => target.MouseWheel(args));
        responder.MouseDragHook += Pointed(static (target, args) => target.MouseDrag(args));
        responder.MouseOverHook += args => Hover(Inside(args.ContentLocation)).Iter(target => target.MouseOver(args));
        responder.MouseLeaveHook += () => Hover(None);
        responder.KeyDownHook += args => _focused.Map(held => held.KeyDown(args)).IfNone(Response.Ignored);
        responder.KeyUpHook += args => _focused.Map(held => held.KeyUp(args)).IfNone(Response.Ignored);
        responder.TextInputHook += args => _focused.Map(held => held.TextInput(args)).IfNone(Response.Ignored);
        responder.RotationHook += args => (Inside(args.ContentLocation) || _focused).Map(held => held.Rotation(args)).IfNone(Response.Ignored);
        responder.GotFocus += (_, _) => Focus(_focused);
        responder.LostFocus += (_, _) => Blurred();
        return unit;
    }

    private Response Grabbed(Option<Responses> target, bool focused, Func<Responses, Response> send, MouseButtons buttons) {
        Response response = target.Map(send).IfNone(Response.Ignored);
        _captured = response is Response.Capture ? target.Map(held => (held, buttons)) : None;
        _ = Focus(response is Response.Capture or Response.Handled ? target : None);
        return response is Response.Ignored && focused ? Response.Release : response;
    }

    private Response Ended(Responses target, ResponseMouseArgs args) {
        _captured = None;
        return target.MouseUp(args) switch {
            Response.Ignored => Response.Release,
            var release => release,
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
            return frame.Begin(point, Bands(layout)) ? Some(Dragged(owner, document, layout, frame, snapping, point)) : None;
        });

    private CanvasDrag Dragged(IDocumentObject owner, Document document, Layout layout, ResizingFrame frame, Option<CanvasSnap> snapping, PointF point) {
        _ = Focus(None);
        ResizeAction undo = new(owner);
        return new CanvasDrag(
            sample => IO.lift(() => Previewed(Widened(CanvasDrag.Resized(snapping, frame, point, sample.ContentLocation, sample.Modifiers).Size, layout))),
            IO.lift(() => Previewed(None))) {
            Commit = IO.lift(() => _preview.Match(Some: _ => Committed(owner, document, undo, Size), None: static () => unit)),
        };
    }

    private static Option<SizeF> Widened(SizeF size, Layout layout)
        => Fit(new SizeF(size.Width + (size.Width - layout.Size.Width), size.Height).Round(), layout.Minimum, layout.Maximum) switch {
            var desired when desired == layout.Size => None,
            var desired => Some(desired),
        };

    private Unit Previewed(Option<SizeF> next)
        => next == _preview ? unit : Shown(next);

    private Unit Shown(Option<SizeF> next) {
        _preview = next;
        return InvalidateOwner();
    }

    private Unit Committed(IDocumentObject owner, Document document, ResizeAction undo, SizeF size) {
        _ = Previewed(None);
        return size != undo.Size && ReferenceEquals(owner.Document, document) && Size == undo.Size ? Recorded(owner, undo, size) : unit;
    }

    private Unit Recorded(IDocumentObject owner, ResizeAction undo, SizeF size) {
        _ = Resize(size);
        owner.AddUndoRecord(new VerbNoun(nameof(Resize), owner.Nomen.Name), undo);
        return unit;
    }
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

    SizeF IResizableAttributes.Size { get => _body.Size; set => _ = _body.Resize(value); }

    public void Move(float dx, float dy) => _inner.Move(dx, dy);

    public bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || _inner.IsCoincident(point);

    public bool Intersects(RectangleF box) => box.Intersects(_body.Bounds) || _inner.Intersects(box);

    public bool IsContained(RectangleF box) => box.Contains(_body.Bounds) && (_inner.Bounds.IsEmpty || _inner.IsContained(box));

    public bool ShowTooltipAt(PointF point) => _body.Bounds.Contains(point) ? _body.ShowTooltipAt(point) : _inner.ShowTooltipAt(point);

    public bool HandleDoubleClick(PointF point) => !_body.Bounds.Contains(point) && _inner.HandleDoubleClick(point);

    public void Layout(Shape shape) => _ = Bare(() => _inner.Layout(shape));

    public void InvalidateLayout() {
        _ = _body.Invalidate();
        _inner.InvalidateLayout();
    }

    public void InvalidateDisplay() => _inner.InvalidateDisplay();

    public void Draw(Context context, Skin skin) {
        _ = Bare(() => _inner.Draw(context, skin));
        _ = _body.Draw(context, skin);
    }

    public Cursor? CursorAt(PointF point) => _body.CursorAt(point).Match(Some: static cursor => cursor, None: () => (_inner as ICursorAwareAttributes)?.CursorAt(point));

    private Unit Bare(Action run) {
        _layingOut = true;
        try {
            run();
        } finally {
            _layingOut = false;
        }

        return unit;
    }
}

internal sealed class VariableBodyAttributes : ComponentAttributes, IAttributes, IResizableAttributes, ICursorAwareAttributes {
    private readonly BodyLayout _body;
    private bool _layingOut;

    public VariableBodyAttributes(Component owner, Body body) : base(owner) => _body = new(this, body, Responder, () => Bounds);

    SizeF IResizableAttributes.Size { get => _body.Size; set => _ = _body.Resize(value); }

    RectangleF IAttributes.Bounds => _layingOut ? Bounds : RectangleF.Union(Bounds, _body.Bounds);

    public override void Layout(Shape shape) => _ = Bare(() => base.Layout(shape));

    private Unit Bare(Action run) {
        _layingOut = true;
        try {
            run();
        } finally {
            _layingOut = false;
        }

        return unit;
    }

    public override void InvalidateLayout() {
        _ = _body?.Invalidate();
        base.InvalidateLayout();
    }

    public override bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || base.IsCoincident(point);

    public override bool Intersects(RectangleF box) => box.Intersects(_body.Bounds) || base.Intersects(box);

    public override bool IsContained(RectangleF box) => box.Contains(_body.Bounds) && base.IsContained(box);

    public override bool ShowTooltipAt(PointF point) => _body.Bounds.Contains(point) ? _body.ShowTooltipAt(point) : base.ShowTooltipAt(point);

    public override bool HandleDoubleClick(PointF point) => !_body.Bounds.Contains(point) && base.HandleDoubleClick(point);

    public override void Draw(Context context, Skin skin) {
        base.Draw(context, skin);
        _ = _body.Draw(context, skin);
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) => _body.CursorAt(point).Match<Cursor?>(Some: static cursor => cursor, None: static () => null);
}
