using System.ComponentModel;
using System.Runtime.CompilerServices;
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
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Body(Func<(SizeF Minimum, SizeF Maximum)> Measure, Action<IDocumentObject, Context, Skin, Shade, RectangleF> Paint) {
    public Option<SizeF> InitialSize { get; init; }
    public Option<IResponsive> Responder { get; init; }
    public Func<PointF, Cursor?> CursorAt { get; init; } = static _ => null;
    public Func<PointF, bool> ShowTooltipAt { get; init; } = static _ => false;
    public IO<Unit> Released { get; init; } = unitIO;

    // --- [INTERFACES]

    public static Func<IDocumentObject, Body> Of<TState>(TimeProvider clock, Interface<TState> declaration, Func<IDocumentObject, Fin<StateSource<TState>>>? state = null)
        where TState : notnull
        => owner => Session.Run(Scopes.Transfer(
            () => new HostedInterface<TState>(clock, owner, () => (state ?? (static held => held.Source<TState>()))(owner), declaration),
            static host => IO.pure(new Body(
                static () => (new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), new SizeF(float.MaxValue, float.MaxValue)),
                (_, context, skin, shade, box) => host.Draw(context, skin, shade, box)) {
                Responder = host,
                CursorAt = host.CursorAt,
                ShowTooltipAt = host.ShowTooltipAt,
                Released = IO.lift(host.Dispose),
            }))).ThrowIfFail();

    public static Func<IDocumentObject, Body> Of<TState>(TimeProvider clock, Seq<Group<TState>> groups, Func<IDocumentObject, Fin<StateSource<TState>>>? state = null)
        where TState : notnull
        => owner => Of(clock, new Interface<TState>(new Tool<TState>(owner.Nomen.Name, groups)) { Collapsed = None }, state)(owner);
}

internal sealed class BodyLayout {
    private sealed record Layout(SizeF Minimum, SizeF Maximum, SizeF Size, Seq<(Body Face, RectangleF Box)> Slots) {
        internal bool Resizable => Minimum != Maximum;
    }

    private const string SizeKey = "Attr.Size";
    private readonly IAttributes _attributes;
    private readonly Seq<Func<IDocumentObject, Body>> _bodies;
    private readonly Responses _responder;
    private readonly Func<RectangleF> _capsule;
    private readonly Func<Response> _cancelResize;
    private readonly Ref<Option<Owned<Unit>>> _watch = Ref(Option<Owned<Unit>>.None);
    private Lazy<Seq<Body>> _faces;
    private Lazy<Layout> _layout;
    private Option<Responses> _focused;
    private Option<(Responses Target, MouseButtons Buttons)> _captured;
    private Option<Responses> _hovered;
    private Option<SizeF> _preview;
    private Canvas? _canvas;
    private bool _layingOut;

    public BodyLayout(IAttributes attributes, Seq<Func<IDocumentObject, Body>> bodies, Responses responder, Func<RectangleF> capsule) {
        (_attributes, _bodies, _responder, _capsule) = (attributes, bodies, responder, capsule);
        _faces = new(Faces);
        _layout = new(Measure);
        _cancelResize = CanvasDrag.Capture(responder, () => _canvas, args => Resizing(args.ContentLocation)).Cancel;
        _ = Respond(responder);
        _ = ObjectDefinition.InDocument(attributes.Owner, () => when(_faces.IsValueCreated, Release).As() >> Scopes.Released(Release));
    }

    private Seq<Body> Faces() => _bodies.Map(face => face(_attributes.Owner)).Map(Redrawn).Strict();

    private Body Redrawn(Body face) => face.Responder.Match(Some: held => Redrawing(face, held.Responder), None: () => face);

    private Body Redrawing(Body face, Responses response) {
        void Redraw(object? sender, EventArgs e) => _canvas?.ScheduleRedraw();
        response.RedrawRequired += Redraw;
        return face with { Released = IO.lift(() => { response.RedrawRequired -= Redraw; }) >> face.Released };
    }

    private IO<Unit> Release
        => Calls.Each(Seq(Scopes.Clear(_watch),
            IO.lift(Refaced).Bind(static prior => Calls.Each(prior.Map(static face => face.Released)).Map(unit)))).Map(unit);

    private Seq<Body> Refaced() {
        Seq<Body> prior = _faces.IsValueCreated ? _faces.Value : [];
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

    internal void Bare(Action draw) {
        bool nested = _layingOut;
        _layingOut = true;
        try {
            draw();
        } finally {
            _layingOut = nested;
        }
    }

    internal RectangleF Including(RectangleF capsule) => _layingOut ? capsule : RectangleF.Union(capsule, Bounds);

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

        Seq<(Body Face, SizeF Min, SizeF Max)> measured = _faces.Value.Map(static face => {
            (SizeF minimum, SizeF maximum) = face.Measure();
            SizeF floor = new(Extent(minimum.Width), Extent(minimum.Height));
            SizeF ceiling = new(Extent(maximum.Width), Extent(maximum.Height));
            return (face, floor, SizeF.Max(floor, ceiling));
        }).Strict();
        (SizeF min, SizeF max, SizeF initial) = measured.Fold((Min: SizeF.Empty, Max: SizeF.Empty, Initial: SizeF.Empty),
            static (held, row) => (Stack(held.Min, row.Min), Stack(held.Max, row.Max), Stack(held.Initial, row.Face.InitialSize.IfNone(row.Min))));
        SizeF requested = _preview.IfNone(() => _attributes.Owner.CustomValues.Get(SizeKey, measured.Exists(static row => row.Face.InitialSize.IsSome)
            ? initial : new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight)));
        SizeF size = Fit(new SizeF(Extent(requested.Width), Extent(requested.Height)), min, max);
        Seq<float> heights = Sizing.Shared(measured.Map(static row =>
            (row.Min.Height, row.Max.Height, row.Min.Height > 0f ? row.Min.Height : 1f)), size.Height);
        Seq<(Body Face, RectangleF Box)> slots = measured.Zip(heights.Zip(heights.Scan(0f, static (top, height) => top + height)),
            (row, extent) => (row.Face, Slot(row.Max.Width, size.Width, extent.Second, extent.First))).Strict();
        return new Layout(min, max, size, slots);
    }

    private static RectangleF Slot(float widest, float width, float top, float height)
        => new((width - float.Min(widest, width)) / 2f, top, float.Min(widest, width), height);

    internal Unit Draw(Context context, Skin skin) {
        IDocumentObject owner = _attributes.Owner;
        _ = context.Control switch {
            Canvas canvas when !ReferenceEquals(canvas, _canvas) && canvas.Document == owner.Document => ignore(Session.Run(Watched(canvas).Scoped())),
            _ => unit,
        };
        Shade shade = skin.Shades[owner];
        RectangleF box = Bounds;
        return ignore(Session.Run(Calls.Each(_layout.Value.Slots.Map(row => (row.Face, Region: row.Box.Move(box.Left, box.Top)))
            .Filter(row => row.Region.Width > 0f && row.Region.Height > 0f && context.Graphics.IsVisible(row.Region))
            .Map(row => IO.lift(() => row.Face.Paint(owner, context, skin, shade, row.Region))))));
    }

    // --- [RESPONSES]

    private IO<Unit> Watched(Canvas canvas)
        => Scopes.Clear(_watch) >> Scopes.Replace(_watch,
            from bound in IO.lift(() => { _canvas = canvas; })
            from released in Scopes.Released(IO.lift(LoseFocus) >> IO.lift(() => { _canvas = null; }))
            from moved in CanvasOperations.DocumentChanged(canvas)
                .Choose(_ => Conversions.Present(canvas.Document != _attributes.Owner.Document, unit))
                .Subscribe(_ => ignore(Session.Run(Scopes.Clear(_watch))))
            from lost in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler)
                .Subscribe(_ => LoseFocus())
            from entered in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
                .Subscribe(args => args.Handled = args.Handled || (args.KeyData is Keys.Enter && Entered(canvas)))
            from lifted in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyUp += handler, handler => canvas.KeyUp -= handler)
                .Subscribe(args => args.Handled = args.Handled || (_responder.HasFocus && _responder.KeyUp(args) is not Response.Ignored))
            select unit);

    private Unit LoseFocus() {
        _ = _cancelResize();
        _ = Blurred();
        return Optional(_canvas).Iter(canvas => {
            _ = Optional(_attributes as IResponsive).Iter(canvas.PopFocus);
            _ = Session.Run(when(Mouse.Buttons is MouseButtons.None, IO.lift(() => ReferenceEquals(Active(canvas), _responder) ? Activated(canvas, null) : unit)).As());
        });
    }

    // --- [KEYBOARD]

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_ActiveResponsive")]
    private static extern Responses? Active(Canvas canvas);

    [Description("The Edit menu asks the active object alone, so while a field has the keyboard and its object is not the active one, Delete removes the object")]
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_ActiveResponsive")]
    private static extern void Activate(Canvas canvas, Responses? responder);

    private static Unit Activated(Canvas canvas, Responses? responder) {
        Activate(canvas, responder);
        return unit;
    }

    [Description("Return on the one selected object. Grasshopper leaves that key free on its canvas, where Tab goes on through its window")]
    private bool Entered(Canvas canvas)
        => _attributes.Owner.FoundingObject is { Selected: true } owner
            && canvas is { FocusObject: null or ResponseHooks, Document: { } document, AllowedActions.AllowObjectResponse: true }
            && toSeq(document.Objects.SelectedObjects.Take(2)) is [var only] && ReferenceEquals(only, owner)
            && Session.Run(IO.lift(() => Active(canvas) is null && Opened(canvas))).IfFail(alternative: false);

    private bool Opened(Canvas canvas) {
        Activate(canvas, _responder);
        bool taken = _layout.Value.Slots.Choose(static row => row.Face.Responder).Exists(held => Takes(held.Responder));
        if (!taken) Activate(canvas, null);
        return taken;

        bool Takes(Responses target) {
            _ = Focus(Some(target));
            return target.KeyDown(new KeyEventArgs(Keys.Tab, KeyEventType.KeyDown)) is Response.Handled or Response.Capture;
        }
    }

    private Unit Blurred() {
        _captured = None;
        _ = Focus(None);
        _ = Hover(None);
        return unit;
    }

    private Option<(Body Face, PointF Local)> Hit(PointF point) {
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
            Some: held => args.Buttons is not MouseButtons.None && (args.Buttons & held.Buttons) is MouseButtons.None ? Response.Handled : Ended(held.Target, args),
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

    // --- [RESIZING]

    internal Option<Cursor> CursorAt(PointF point) {
        Layout layout = _layout.Value;
        RectangleF bounds = Bounds;
        return (layout.Resizable && point.Y > bounds.Top && bounds.Contains(point)
            ? Optional(new ResizingFrame(bounds, layout.Minimum, layout.Maximum).CursorAt(point, Bands(layout)))
            : None) || Hit(point).Bind(static hit => Optional(hit.Face.CursorAt(hit.Local)));
    }

    private Padding Bands(Layout layout) {
        Padding bands = CanvasDrag.Bands(layout.Minimum, layout.Maximum, _canvas?.Projection.Zoom ?? 1f);
        return new Padding(bands.Left, 0, bands.Right, bands.Bottom);
    }

    private Option<CanvasDrag> Resizing(PointF point)
        => Optional(_attributes.Owner.Document).Filter(_ => _layout.Value.Resizable && point.Y > Bounds.Top && Bounds.Contains(point)).Bind(document => {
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
        IO<Unit> restore = IO.lift(() => Previewed(None));
        return new CanvasDrag(
            sample => IO.lift(() => Previewed(Widened(CanvasDrag.Resized(snapping, frame, point, sample.ContentLocation, sample.Modifiers).Size, layout))),
            restore) {
            Commit = IO.lift(() => _preview).Bind(next => restore >> next.Traverse(size =>
                document.Edit((nameof(Resize), owner.Nomen.Name), IO.lift(() => Fault.Unless(Size == layout.Size, RhinoReason.Declined, owner.InstanceId)
                    .Map(_ => Seq(DocumentEdit.Resize(owner, size)))))).As().Map(unit)),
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
}

internal sealed class BodyAttributes : IAttributes, IResponsive, IResizableAttributes, ICursorAwareAttributes {
    private readonly IAttributes _inner;
    private readonly BodyLayout _body;

    public Responses Responder { get; }

    public BodyAttributes(IAttributes inner, Seq<Func<IDocumentObject, Body>> bodies) {
        _inner = inner;
        Responder = (inner as IResponsive)?.Responder ?? new ResponseHooks();
        _body = new(this, bodies, Responder, () => inner.Bounds);
    }

    public IDocumentObject Owner => _inner.Owner;

    public PointF Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }

    public RectangleF Bounds => _body.Including(_inner.Bounds);

    public RectangleF AggregateBounds => _body.Including(_inner.AggregateBounds);

    public bool Snappable => _inner.Snappable;

    SizeF IResizableAttributes.Size { get => _body.Size; set => _ = _body.Resize(value); }

    public void Move(float dx, float dy) => _inner.Move(dx, dy);

    public bool IsCoincident(PointF point) => _body.Bounds.Contains(point) || _inner.IsCoincident(point);

    public bool Intersects(RectangleF box) => box.Intersects(_body.Bounds) || _inner.Intersects(box);

    public bool IsContained(RectangleF box) => box.Contains(_body.Bounds) && (_inner.Bounds.IsEmpty || _inner.IsContained(box));

    public bool ShowTooltipAt(PointF point) => _body.Bounds.Contains(point) ? _body.ShowTooltipAt(point) : _inner.ShowTooltipAt(point);

    public bool HandleDoubleClick(PointF point) => !_body.Bounds.Contains(point) && _inner.HandleDoubleClick(point);

    public void Layout(Shape shape) => _body.Bare(() => _inner.Layout(shape));

    public void InvalidateLayout() {
        _ = _body.Invalidate();
        _inner.InvalidateLayout();
    }

    public void InvalidateDisplay() => _inner.InvalidateDisplay();

    public void Draw(Context context, Skin skin) {
        _body.Bare(() => _inner.Draw(context, skin));
        _ = _body.Draw(context, skin);
    }

    public Cursor? CursorAt(PointF point) => _body.CursorAt(point).Match(Some: static cursor => cursor, None: () => (_inner as ICursorAwareAttributes)?.CursorAt(point));
}

internal sealed class VariableBodyAttributes : ComponentAttributes, IAttributes, IResizableAttributes, ICursorAwareAttributes {
    private readonly BodyLayout _body;

    public VariableBodyAttributes(Component owner, Seq<Func<IDocumentObject, Body>> bodies) : base(owner) => _body = new(this, bodies, Responder, () => Bounds);

    SizeF IResizableAttributes.Size { get => _body.Size; set => _ = _body.Resize(value); }

    RectangleF IAttributes.Bounds => _body.Including(Bounds);

    public override void Layout(Shape shape) => _body.Bare(() => base.Layout(shape));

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

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) => _body.CursorAt(point).ValueUnsafe();
}
