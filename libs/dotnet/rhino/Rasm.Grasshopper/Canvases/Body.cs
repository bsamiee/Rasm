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
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Body(Func<(SizeF Minimum, SizeF Maximum)> Measure, Action<IDocumentObject, Context, Skin, Shade, RectangleF> Paint) {
    public Option<SizeF> InitialSize { get; init; }
    public Option<IResponsive> Responder { get; init; }
    public Func<PointF, Cursor?> CursorAt { get; init; } = static _ => null;
    public Func<PointF, bool> ShowTooltipAt { get; init; } = static _ => false;
    public IO<Unit> Released { get; init; } = unitIO;

    public static Func<IDocumentObject, Body> Of<TState>(TimeProvider clock, Interface<TState> declaration, Func<IDocumentObject, Fin<StateSource<TState>>>? state = null)
        where TState : notnull
        => owner => {
            HostedInterface<TState> host = new(clock, owner, () => state?.Invoke(owner) ?? owner.Source<TState>(), declaration);
            return new Body(
                static () => (new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.LargeObjectHeight), new SizeF(float.MaxValue, float.MaxValue)),
                (_, context, skin, shade, box) => host.Draw(context, skin, shade, box)) {
                Responder = host,
                CursorAt = host.CursorAt,
                ShowTooltipAt = host.ShowTooltipAt,
                Released = IO.lift(host.Dispose),
            };
        };

    public static Func<IDocumentObject, Body> Of<TState>(TimeProvider clock, Seq<Group<TState>> groups, Func<IDocumentObject, Fin<StateSource<TState>>>? state = null)
        where TState : notnull
        => owner => Of(clock, new Interface<TState>(new Tool<TState>(owner.Nomen.Name, groups)) { Collapsed = None }, state)(owner);
}

internal sealed class BodyLayout {
    private sealed record Layout(SizeF Minimum, SizeF Maximum, SizeF Size, Seq<(Body Face, RectangleF Box)> Slots);
    private const string SizeKey = "Attr.Size";
    private static readonly ConditionalWeakTable<Canvas, HostEvent<Action<BodyLayout>>> s_events = [];

    private readonly IBodyAttributes _attributes;
    private readonly Seq<Func<IDocumentObject, Body>> _bodies;
    private readonly Func<RectangleF> _capsule;
    private readonly Func<Response> _cancelResize;
    private readonly Attachment<Canvas> _watch;
    private Lazy<Seq<Body>> _faces;
    private Lazy<Layout> _layout;
    private Option<Responses> _focused;
    private Option<(Responses Target, MouseButtons Buttons)> _captured;
    private Option<Responses> _hovered;
    private Option<Responses> _rotation;
    private Option<SizeF> _preview;
    private Canvas? _canvas;
    private bool _layingOut;

    public BodyLayout(IBodyAttributes attributes, Seq<Func<IDocumentObject, Body>> bodies, Func<RectangleF> capsule) {
        (_attributes, _bodies, _capsule) = (attributes, bodies, capsule);
        _faces = new(Faces);
        _layout = new(Measure);
        _watch = new(Watched);
        _cancelResize = CanvasDrag.Capture(attributes.Responder, () => _canvas, args => Resizing(args.ContentLocation)).Cancel;
        Respond(attributes.Responder);
        _ = ObjectDefinition.InDocument(attributes.Owner, () => when(_faces.IsValueCreated, Release).As() >> Scopes.Released(Release));
    }

    internal SizeF Size => _layout.Value.Size;

    internal RectangleF Bounds {
        get {
            RectangleF capsule = _capsule();
            SizeF size = Size;
            float baseline = _attributes.Owner is IPinCushion { Pins: { BelowCount: > 0 } pins }
                ? pins.Below.Last().PinAttributes.Bounds.Bottom : capsule.Bottom;
            return new RectangleF(new PointF(capsule.Center.X - size.Width / 2f, baseline + StandardLayout.IconPadding), size);
        }
    }

    private IO<Unit> Release
        => Seq(_watch.Set(target: null), IO.lift(Refaced).Bind(static prior => prior.Map(static face => face.Released).RunEvery())).RunEvery();

    private Seq<Body> Faces()
        => Session.Run(_bodies.MapM(make => Scopes.Acquired(IO.lift(() => Redrawn(make(_attributes.Owner))), static face => face.Released))
            .BracketFail()).ThrowIfFail();

    private Body Redrawn(Body face) {
        void Redraw(object? sender, EventArgs e) => _canvas?.ScheduleRedraw();
        _ = face.Responder.Iter(held => held.Responder.RedrawRequired += Redraw);
        return face with { Released = IO.lift(() => face.Responder.Iter(held => held.Responder.RedrawRequired -= Redraw)).Ensuring(face.Released) };
    }

    private Seq<Body> Refaced() {
        Seq<Body> prior = _faces.IsValueCreated ? _faces.Value : [];
        _faces = new(Faces);
        Invalidate();
        return prior;
    }

    // --- [LAYOUT]

    internal void Invalidate() => _layout = new(Measure);

    internal Unit Resize(SizeF value) {
        Layout layout = _layout.Value;
        _attributes.Owner.CustomValues.Set(SizeKey, Fit(value.Round(), layout.Minimum, layout.Maximum));
        return InvalidateOwner();
    }

    private Unit InvalidateOwner() {
        Invalidate();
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
        Seq<(Body Face, float Width, float Height)> slots = measured.Zip(heights, (row, height) => (row.Face, float.Min(row.Max.Width, size.Width), height));
        return new Layout(min, max, size, slots.Offsets(0f, static (top, row) => top + row.Height,
            (row, top) => (row.Face, new RectangleF((size.Width - row.Width) / 2f, top, row.Width, row.Height))).Strict());
    }

    internal Unit Draw(Context context, Skin skin) {
        IDocumentObject owner = _attributes.Owner;
        _ = context.Control switch {
            Canvas canvas when !ReferenceEquals(canvas, _canvas) && canvas.Document == owner.Document => ignore(Session.Run(_watch.Set(canvas).Scoped())),
            _ => unit,
        };
        Shade shade = skin.Shades[owner];
        RectangleF box = Bounds;
        return ignore(Session.Run(_layout.Value.Slots.Map(row => (row.Face, Region: row.Box.Move(box.Left, box.Top)))
            .Filter(row => row.Region.Width > 0f && row.Region.Height > 0f && context.Graphics.IsVisible(row.Region))
            .Map(row => IO.lift(() => row.Face.Paint(owner, context, skin, shade, row.Region))).RunEvery()));
    }

    // --- [RESPONSES]

    private IO<Unit> Watched(Canvas canvas)
        => Scopes.Acquired(IO.lift(() => { _canvas = canvas; }), _ => IO.lift(() => LoseFocus(canvas, detached: true)).Ensuring(IO.lift(() => { _canvas = null; })))
            >> s_events.GetValue(canvas, Events).Subscribe(react => Conversions.Present(ReferenceEquals(_canvas, canvas), this).Iter(react));

    private static HostEvent<Action<BodyLayout>> Events(Canvas canvas)
        => new HostEvent<Action<BodyLayout>>(nameof(BodyLayout), deliver =>
            from moved in CanvasOperations.Leaving(canvas).Subscribe(_ => deliver(static body => ignore(Session.Run(body._watch.Set(target: null)))))
            from lost in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler)
                .Subscribe(_ => deliver(body => body.LoseFocus(canvas)))
            from entered in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
                .Choose(static args => Conversions.Present(!args.Handled && args.KeyData is Keys.Enter, args))
                .Subscribe(args => deliver(body => args.Handled = args.Handled || body.Entered(canvas)))
            from lifted in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyUp += handler, handler => canvas.KeyUp -= handler)
                .Subscribe(args => deliver(body => args.Handled = args.Handled
                    || (body._attributes.Responder.HasFocus && body._attributes.Responder.KeyUp(args) is not Response.Ignored)))
            select unit).Shared();

    private void LoseFocus(Canvas canvas, bool detached = false) {
        Response resize = _cancelResize();
        Blurred();
        canvas.PopFocus(_attributes);
        if (ReferenceEquals(canvas.ActiveResponsive, _attributes.Responder) && (detached || resize is not Response.Release || Mouse.Buttons is MouseButtons.None))
            canvas.ActiveResponsive = null;
    }

    private bool Entered(Canvas canvas)
        => _attributes.Owner.FoundingObject is { Selected: true } owner
            && canvas is { FocusObject: null or ResponseHooks, Document: { } document, AllowedActions.AllowObjectResponse: true }
            && toSeq(document.Objects.SelectedObjects.Take(2)) is [var only] && ReferenceEquals(only, owner)
            && Session.Run(IO.lift(() => canvas.ActiveResponsive is null && Opened(canvas))).IfFail(alternative: false);

    private bool Opened(Canvas canvas) {
        bool taken = false;
        try {
            canvas.ActiveResponsive = _attributes.Responder;
            return taken = Responders.Exists(held => Takes(held.Responder));
        } finally {
            if (!taken && ReferenceEquals(canvas.ActiveResponsive, _attributes.Responder)) canvas.ActiveResponsive = null;
        }

        bool Takes(Responses target) {
            _ = Focus(Some(target));
            return target.KeyDown(new KeyEventArgs(Keys.Tab, KeyEventType.KeyDown)) is Response.Handled or Response.Capture
                && target.KeyUp(new KeyEventArgs(Keys.Tab, KeyEventType.KeyUp)) is not Response.Release;
        }
    }

    private void Blurred() {
        (_captured, _rotation) = (None, None);
        _ = Focus(None);
        _ = Hover(None);
    }

    private Option<(Body Face, PointF Local)> Hit(PointF point) {
        RectangleF box = Bounds;
        PointF local = new(point.X - box.Left, point.Y - box.Top);
        return _layout.Value.Slots.Find(row => row.Box.Width > 0f && row.Box.Height > 0f && row.Box.Contains(local))
            .Map(row => (row.Face, new PointF(local.X - row.Box.Left, local.Y - row.Box.Top)));
    }

    internal bool ShowTooltipAt(PointF point) => Hit(point).Exists(static hit => hit.Face.ShowTooltipAt(hit.Local));

    private Seq<IResponsive> Responders => _faces.Value.Choose(static face => face.Responder);

    internal MotionType Motions => Responders.Fold(MotionType.None, static (types, responder) =>
        responder is INestedNavigation target ? types | target.MotionTypes : types);

    private Option<IResponsive> ResponderAt(PointF point) => Hit(point).Bind(static hit => hit.Face.Responder);

    internal Option<(INestedNavigation Target, object State)> Begin(PointF from, MotionType motion)
        => ResponderAt(from).Bind(responder => responder is INestedNavigation target && target.MotionTypes.HasFlag(motion) && target.MotionBoundary.Contains(from)
            && (motion is MotionType.Pan ? target.BeginPan(from, out object held) : target.BeginZoom(from, out held))
                ? Some((target, held)) : None);

    private Option<Responses> Inside(PointF point) => ResponderAt(point).Map(static held => held.Responder);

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

    private void Respond(Responses responder) {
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
        responder.RotationHook += args => {
            if (args.IsNewGesture) _rotation = Inside(args.ContentLocation) || _focused;
            return _rotation.Map(held => held.Rotation(args)).IfNone(Response.Ignored);
        };
        responder.GotFocus += (_, _) => Focus(_focused);
        responder.LostFocus += (_, _) => Blurred();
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

    internal Option<Cursor> CursorAt(PointF point)
        => Frame(point).Bind(hit => Optional(hit.Frame.CursorAt(point, hit.Bands))) || Hit(point).Bind(static hit => Optional(hit.Face.CursorAt(hit.Local)));

    private Option<(ResizingFrame Frame, Padding Bands)> Frame(PointF point) {
        Layout layout = _layout.Value;
        RectangleF bounds = Bounds;
        SizeF EdgeLimits(SizeF size) => new(float.Lerp(layout.Size.Width, size.Width, 0.5f), size.Height);
        return Conversions.Present(layout.Minimum != layout.Maximum && point.Y > bounds.Top && bounds.Contains(point), bounds).Map(box => {
            Padding bands = CanvasDrag.Bands(layout.Minimum, layout.Maximum, _canvas?.Projection.Zoom ?? 1f);
            return (new ResizingFrame(box, EdgeLimits(layout.Minimum), EdgeLimits(layout.Maximum)), new Padding(bands.Left, 0, bands.Right, bands.Bottom));
        });
    }

    private Option<CanvasDrag> Resizing(PointF point) {
        IDocumentObject owner = _attributes.Owner;
        return from document in Optional(owner.Document)
               from hit in Frame(point)
               where hit.Frame.Begin(point, hit.Bands)
               let layout = _layout.Value
               let snapping = Optional(_canvas).Filter(canvas => canvas.Document == document).Bind(canvas => CanvasSnap.For(canvas, owner.InstanceId))
               let restore = IO.lift(() => Previewed(None))
               select Focus(None).Return(new CanvasDrag(
                   sample => IO.lift(() => Previewed(Widened(CanvasDrag.Resized(snapping, hit.Frame, point, sample).Size, layout))), restore) {
                   Commit = IO.lift(() => _preview).Bind(next => restore >> next.Traverse(size =>
                       document.Edit((nameof(Resize), owner.Nomen.Name), IO.lift(() => Fault.Unless(Size == layout.Size, RhinoReason.Declined, owner.InstanceId)
                           .Map(_ => Seq(DocumentEdit.Resize(owner, size)))))).As().Map(unit)),
               });
    }

    private static Option<SizeF> Widened(SizeF size, Layout layout)
        => Some(Fit(new SizeF(size.Width + (size.Width - layout.Size.Width), size.Height).Round(), layout.Minimum, layout.Maximum)).Filter(desired => desired != layout.Size);

    private Unit Previewed(Option<SizeF> next) {
        bool changed = next != _preview;
        _preview = next;
        return changed ? InvalidateOwner() : unit;
    }
}

internal interface IBodyAttributes : IAttributes, IResponsive, IResizableAttributes, ICursorAwareAttributes, INestedNavigation {
    public BodyLayout Body { get; }
    SizeF IResizableAttributes.Size { get => Body.Size; set => _ = Body.Resize(value); }
    MotionType INestedNavigation.MotionTypes => Body.Motions;
    RectangleF INestedNavigation.MotionBoundary => Body.Bounds;

    bool INestedNavigation.BeginPan(PointF from, out object state) => Started(Body.Begin(from, MotionType.Pan), out state);
    bool INestedNavigation.BeginZoom(PointF from, out object state) => Started(Body.Begin(from, MotionType.Zoom), out state);

    private static bool Started(Option<(INestedNavigation Target, object State)> begun, out object state) {
        (bool active, state) = begun.Match<(bool, object)>(static pair => (true, pair), static () => (false, unit));
        return active;
    }

    bool INestedNavigation.ContinuePan(PointF from, float dx, float dy, object state)
        => state is (INestedNavigation target, var held) && target.ContinuePan(from, dx, dy, held);

    bool INestedNavigation.ContinueZoom(PointF from, float factor, object state)
        => state is (INestedNavigation target, var held) && target.ContinueZoom(from, factor, held);
}

internal sealed class BodyAttributes : IBodyAttributes {
    private readonly IAttributes _inner;
    public BodyLayout Body { get; }

    public Responses Responder { get; }

    public BodyAttributes(IAttributes inner, Seq<Func<IDocumentObject, Body>> bodies) {
        _inner = inner;
        Responder = (inner as IResponsive)?.Responder ?? new ResponseHooks();
        Body = new(this, bodies, () => inner.Bounds);
    }

    public IDocumentObject Owner => _inner.Owner;
    public PointF Pivot { get => _inner.Pivot; set => _inner.Pivot = value; }
    public RectangleF Bounds => Body.Including(_inner.Bounds);
    public RectangleF AggregateBounds => Body.Including(_inner.AggregateBounds);
    public bool Snappable => _inner.Snappable;

    public void Move(float dx, float dy) => _inner.Move(dx, dy);
    public bool IsCoincident(PointF point) => Body.Bounds.Contains(point) || _inner.IsCoincident(point);
    public bool Intersects(RectangleF box) => box.Intersects(Body.Bounds) || _inner.Intersects(box);
    public bool IsContained(RectangleF box) => box.Contains(Body.Bounds) && (_inner.Bounds.IsEmpty || _inner.IsContained(box));
    public bool ShowTooltipAt(PointF point) => Body.Bounds.Contains(point) ? Body.ShowTooltipAt(point) : _inner.ShowTooltipAt(point);
    public bool HandleDoubleClick(PointF point) => !Body.Bounds.Contains(point) && _inner.HandleDoubleClick(point);
    public void Layout(Shape shape) => Body.Bare(() => _inner.Layout(shape));

    public void InvalidateLayout() {
        Body.Invalidate();
        _inner.InvalidateLayout();
    }

    public void InvalidateDisplay() => _inner.InvalidateDisplay();

    public void Draw(Context context, Skin skin) {
        Body.Bare(() => _inner.Draw(context, skin));
        _ = Body.Draw(context, skin);
    }

    public Cursor? CursorAt(PointF point) => Body.CursorAt(point).Match(Some: static cursor => cursor, None: () => (_inner as ICursorAwareAttributes)?.CursorAt(point));
}

internal sealed class VariableBodyAttributes : ComponentAttributes, IBodyAttributes {
    public BodyLayout Body { get; }

    public VariableBodyAttributes(Component owner, Seq<Func<IDocumentObject, Body>> bodies) : base(owner) => Body = new(this, bodies, () => Bounds);

    RectangleF IAttributes.Bounds => Body.Including(Bounds);

    public override void Layout(Shape shape) => Body.Bare(() => base.Layout(shape));

    public override void InvalidateLayout() {
        Body?.Invalidate();
        base.InvalidateLayout();
    }

    public override bool IsCoincident(PointF point) => Body.Bounds.Contains(point) || base.IsCoincident(point);
    public override bool Intersects(RectangleF box) => box.Intersects(Body.Bounds) || base.Intersects(box);
    public override bool IsContained(RectangleF box) => box.Contains(Body.Bounds) && base.IsContained(box);
    public override bool ShowTooltipAt(PointF point) => Body.Bounds.Contains(point) ? Body.ShowTooltipAt(point) : base.ShowTooltipAt(point);
    public override bool HandleDoubleClick(PointF point) => !Body.Bounds.Contains(point) && base.HandleDoubleClick(point);

    public override void Draw(Context context, Skin skin) {
        base.Draw(context, skin);
        _ = Body.Draw(context, skin);
    }

    Cursor? ICursorAwareAttributes.CursorAt(PointF point) => Body.CursorAt(point).ValueUnsafe();
}
