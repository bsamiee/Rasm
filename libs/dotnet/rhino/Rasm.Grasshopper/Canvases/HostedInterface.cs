using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Eto.Forms;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Tooltip;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class HostedInterface<TState>(TimeProvider clock, IDocumentObject owner, Func<Fin<StateSource<TState>>> source, Interface<TState> declaration)
    : Responses, IResponsive, INestedNavigation, IDisposable where TState : notnull {
    private sealed record Opened(EnvIO Scope, CanvasHost Host, InterfaceSession<TState> Session, RasterSurface Raster);

    private RectangleF _box;
    private (SKPoint Offset, SizeF Size, float Scale) _seen;
    private Option<PointerButton> _pressed;
    private HashSet<Keys> _struck;
    private EtoTextInput? _text;
    private Canvas? _canvas;
    private Context? _drawing;
    private ObjectSolutionState? _openedAt;
    private Opened? _opened;
    private Option<Error> _error;
    private bool _disposed;
    private bool _dirty = true;

    public Responses Responder => this;
    private Presentation Shown => _opened?.Host.Shown ?? Presentation.Empty;
    private bool Attached => !_disposed && _canvas?.Document is { } document && ReferenceEquals(owner.Document, document);
    private bool Owns => Shown.KeyboardOwner.IsSome || _opened is { Host.Dragging: true };

    // --- [LIFECYCLE]

    private static IO<HostAppearance> Styled(Canvas canvas, FontCatalog fonts, ShadeState state)
        => EtoAppearance.Read(canvas, fonts).Map(platform => CanvasAppearance.Of(platform, canvas.Skin, state));

    private IO<Unit> Watch(Canvas canvas, CanvasHost host, FontCatalog fonts) {
        return from themed in CanvasAppearance.Watch(canvas, owner).Within(Restyled)
               from ended in Scopes.Released(Ended)
               from gained in HostEvent.Of(handler => GotFocus += handler, handler => GotFocus -= handler).Within(_ => IO.lift(Typing))
               from resumed in when(HasFocus, IO.lift(Typing)).As()
               from lost in HostEvent.Of(handler => LostFocus += handler, handler => LostFocus -= handler).Within(_ => IO.lift(Cleared))
               from swapped in CanvasOperations.Leaving(canvas).Subscribe(_ => ignore(ReferenceEquals(canvas, _canvas) ? Close() : unit))
               select unit;

        IO<Unit> Restyled(ShadeState state) => Styled(canvas, fonts, state).Bind(appearance => host.Send(appearance)).Map(unit);

        void Typing() {
            Ended();
            _text = new EtoTextInput(canvas, () => host.Shown.Entering, Sent, (pane, area) => host.Shown.Find(pane).Map(shown => canvas.Map(
                new RectangleF(_box.Left + shown.Frame.Left + area.Left, _box.Top + shown.Frame.Top + area.Top, area.Width, area.Height), CoordinateSystem.Content, CoordinateSystem.Control)));
            _ = _text.Follow();
        }
    }

    private Unit Close(bool disposing = false) {
        try {
            Cleared();
        } finally {
            (_pressed, _canvas, _openedAt, _error, _dirty) = (None, null, null, None, true);
            _disposed |= disposing;
            Scopes.Close(Interlocked.Exchange(ref _opened, value: null)?.Scope);
        }

        return unit;
    }

    private Unit Open(Canvas canvas, Stage stage) {
        _ = Close();
        (_canvas, _openedAt) = (canvas, owner.State);
        _ = Session.Run(Scopes.Transfer(
            static () => EnvIO.New(token: CancellationToken.None),
            scope => Scopes.Retained(
                from state in IO.lift(source)
                from fonts in CanvasAppearance.Fonts
                from appearance in Styled(canvas, fonts, ShadeState.Of(owner, canvas))
                from host in Scopes.Acquired(IO.lift(() => new CanvasHost(appearance, clock) {
                    Invalidated = () => Active(scope).Iter(Redraw),
                    Presented = _ => Active(scope).Iter(_ => _text?.Follow()),
                    Requested = request => Requested(request, scope),
                }))
                from sized in host.Send(stage)
                let start = declaration.Start.IfNone(() => new Key.Named(owner.Nomen.Name))
                from session in declaration.Open(host, state, clock, StateSource.Held(new SessionLayout(start)))
                select (Session: session, Host: host, Fonts: fonts), static held => held.Session.Close()).Bind(held =>
                from raster in Scopes.Acquired(IO.lift(static () => new RasterSurface()))
                from watched in Watch(canvas, held.Host, held.Fonts)
                select new Opened(scope, held.Host, held.Session, raster)).Scoped(Some(scope))))
            .Match(Succ: opened => ignore(_opened = opened), Fail: error => ignore(_error = Some(error)));
        return unit;
    }

    private Option<Canvas> Active(EnvIO scope) => Optional(_canvas).Filter(_ => Attached && ReferenceEquals(_opened?.Scope, scope));

    private IO<Unit> Requested(HostRequest request, EnvIO scope)
        => request switch {
            HostRequest.Copy copy => IO.lift(() => EtoTransfer.Copy(copy.Transfer)),
            HostRequest.Paste paste => IO.lift(static () => EtoTransfer.Copied).Bind(read => read.Map(paste.Answer).IfNone(unitIO)),
            HostRequest.Browse browse => IO.lift(() => Application.Instance.AsyncInvoke(() => Active(scope)
                .Bind(canvas => canvas.Browse(browse.Rules, browse.Current)).Filter(_ => Active(scope).IsSome).Iter(path => ignore(Session.Run(browse.Answer(path)))))),
            HostRequest.Drag or HostRequest.Announce or HostRequest.Haptic => unitIO,
        };

    private void Ended() => Interlocked.Exchange(ref _text, value: null)?.Dispose();

    private void Cleared() {
        Ended();
        _struck = [];
        Option<PointerButton> held = _pressed;
        _pressed = None;
        _ = held.Iter(button => Sent(new InputEvent.Pointer(EditPhase.Cancel, SKPoint.Empty, button, 0)));
        _ = Shown.KeyboardOwner.Iter(_ => Sent(new InputEvent.Unfocused()));
        MouseLeave();
    }

    // --- [DRAWING]

    internal void Draw(Context context, Skin skin, Shade shade, RectangleF box) {
        bool exported = context.Bitmap is not null;
        _box = exported ? _box : box;
        Canvas? canvas = context.Control as Canvas ?? _canvas ?? Editor.Instance?.Canvas;
        Stage stage = new(SKRect.Create(box.Width, box.Height), context.Zoom * (exported ? 1f : canvas?.ParentWindow?.LogicalPixelSize ?? 1f));
        _ = canvas switch {
            { Document: { } document } live when !_disposed && ReferenceEquals(document, owner.Document)
                && (live != _canvas || (_opened is null && _error.IsSome && !ReferenceEquals(_openedAt, owner.State))) => Open(live, stage),
            _ => unit,
        };
        _ = (Attached ? _opened : null) switch {
            { } live when exported => Session.Run(Exported(live.Session, context.Graphics, box, stage.Scale))
                .IfFail(error => DrawError(context.Graphics, skin, shade, box, error)),
            { } live => Painted(live, context, box, stage).IfFail(error => {
                (_error, _dirty) = (Some(error), true);
                return DrawError(context.Graphics, skin, shade, box, error);
            }),
            null => _error.Iter(error => DrawError(context.Graphics, skin, shade, box, error)),
        };
    }

    private Fin<Unit> Painted(Opened live, Context context, RectangleF box, Stage stage) {
        RectangleF view = _canvas?.VisibleFrame ?? box;
        RectangleF shown = box.Width > view.Width || box.Height > view.Height ? RectangleF.Intersect(box, view) : box;
        (SKPoint Offset, SizeF Size, float Scale) seen = (Local(shown.Location), shown.Size, stage.Scale);
        (_seen, _dirty, _drawing) = (seen, _dirty || seen != _seen, context);
        try {
            return Session.Run(live.Host.Send(stage)).Bind(_ => _dirty ? Repainted() : live.Raster.Drawn(context.Graphics, shown));
        } finally {
            _drawing = null;
        }

        Fin<Unit> Repainted() {
            _dirty = false;
            return live.Raster.Drawn(context.Graphics, shown, stage.Scale, canvas => {
                canvas.Translate(-seen.Offset.X, -seen.Offset.Y);
                live.Host.Draw(canvas).Run();
            }).Map(_ => ignore(_error = None));
        }
    }

    private static IO<Unit> Exported(InterfaceSession<TState> session, Graphics graphics, RectangleF box, float scale)
        => (from raster in use(static () => new RasterSurface())
            from still in session.Renderer()
            from picture in use(still.Image(scale: scale))
            from drawn in IO.lift(() => raster.Drawn(graphics, picture, box))
            select drawn).Bracket();

    private void Redraw(Canvas canvas) {
        _dirty = true;
        if (_drawing is { } context) context.Invalidate();
        else canvas.ScheduleRedraw();
    }

    private static Unit DrawError(Graphics graphics, Skin skin, Shade shade, RectangleF box, Error error) {
        graphics.FillRectangle(shade.Apex, box);
        using SolidBrush ink = new(skin.Messaging.Error);
        graphics.DrawText(skin.Shape.FontWord, ink, box, error.Message);
        return unit;
    }

    // --- [INPUT]

    public Cursor? CursorAt(PointF local) => Shown.Hit(new SKPoint(local.X, local.Y), Touches.None).Map(_ => Shown.Cursor.Cursor).ValueUnsafe();

    public bool ShowTooltipAt(PointF _) => _error.Exists(error => {
        Frame.Show(owner.Icon, owner.Nomen.Name, error.Message, errors: true);
        return true;
    });

    private SKPoint Local(PointF point) => new(point.X - _box.Left, point.Y - _box.Top);

    private bool Sent(InputEvent input) => Attached && _opened is { } live && Session.Run(live.Host.Send(input)).IfFail(alternative: false);

    private Response Pressed(ResponseMouseArgs args, int clicks) {
        if (_pressed.IsSome) return Response.Handled;
        Opened? live = _opened;
        _pressed = args.Buttons.Button.Filter(button => Sent(Pointer(EditPhase.Begin, args, button, clicks)) && ReferenceEquals(live, _opened));
        return _pressed.IsSome ? Response.Capture : Response.Ignored;
    }

    private Response Moved(EditPhase phase, ResponseMouseArgs args) {
        Option<PointerButton> held = _pressed;
        if (phase == EditPhase.Commit) _pressed = None;
        _ = held.Iter(button => Sent(Pointer(phase, args, button, 0)));
        return held.IsNone ? Response.Ignored : phase == EditPhase.Commit && Shown.KeyboardOwner.IsNone ? Response.Release : Response.Handled;
    }

    private InputEvent.Pointer Pointer(EditPhase phase, ResponseMouseArgs args, PointerButton button, int clicks)
        => new(phase, Local(args.ContentLocation), button, clicks) {
            Stylus = new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, Eraser: false),
            Modifiers = args.Modifiers.KeyModifiers,
        };

    public override Response MouseDown(ResponseMouseArgs e) => Pressed(e, 1);
    public override Response MouseDrag(ResponseMouseArgs e) => Moved(EditPhase.Step, e);
    public override Response MouseUp(ResponseMouseArgs e) => Moved(EditPhase.Commit, e);
    public override Response MouseDoubleClick(ResponseMouseArgs e) => Pressed(e, 2);
    public override void MouseOver(ResponseMouseArgs e) => _ = Sent(new InputEvent.Hover(Local(e.ContentLocation)) { Modifiers = e.Modifiers.KeyModifiers });
    public override void MouseLeave() => _ = Sent(new InputEvent.Hover(None));

    public override Response MouseWheel(ResponseMouseArgs e)
        => Sent(new InputEvent.Scroll(EditPhase.Step, Local(e.ContentLocation), new Vector2(-e.Delta.Width, -e.Delta.Height)) {
            Modifiers = e.Modifiers.KeyModifiers,
            IsDirectionInvertedFromDevice = e.UnderlyingEtoEventArgs.IsDirectionInverted,
        }) ? Response.Handled : Response.Ignored;

    public override Response Rotation(ResponseRotationArgs e)
        => Sent(new InputEvent.Rotate(EditPhase.Step, Local(e.ContentLocation), float.DegreesToRadians(e.Rotation)))
            ? Response.Handled : Response.Ignored;

    RectangleF INestedNavigation.MotionBoundary => _box;
    MotionType INestedNavigation.MotionTypes => Shown.Panes.Fold(MotionType.None, static (motions, pane) => !pane.Visible ? motions
        : pane.Touches.Fold(motions, static (types, shape) => types
            | (shape.Takes.HasFlag(Touches.Scroll) ? MotionType.Pan : MotionType.None)
            | (shape.Takes.HasFlag(Touches.Magnify) ? MotionType.Zoom : MotionType.None)));

    bool INestedNavigation.BeginPan(PointF from, out object state) => Begin(from, Touches.Scroll, out state);
    bool INestedNavigation.BeginZoom(PointF from, out object state) => Begin(from, Touches.Magnify, out state);

    private bool Begin(PointF from, Touches needed, out object state) {
        SKPoint at = Local(from);
        Opened? live = _opened;
        Vector2 prior = Vector2.Zero;
        state = (Func<Vector2, bool>)Moved;
        return Attached && Shown.Hit(at, needed).IsSome;

        bool Moved(Vector2 current) {
            Vector2 delta = current - prior;
            prior = current;
            return ReferenceEquals(_opened, live) && delta != Vector2.Zero && Sent(needed is Touches.Scroll
                ? new InputEvent.Scroll(EditPhase.Step, at, delta) { Precise = true }
                : new InputEvent.Magnify(EditPhase.Step, at, (float)new DomainF(0f, 1f, 0d, 1d).Zoom(0f, -delta.Y).Max - 1f));
        }
    }

    bool INestedNavigation.ContinuePan(PointF from, float dx, float dy, object state) => state is Func<Vector2, bool> moved && moved(new(dx, dy));
    bool INestedNavigation.ContinueZoom(PointF from, float factor, object state) => state is Func<Vector2, bool> moved && moved(new(0f, factor));

    public override Response TextInput(TextInputEventArgs e) => Owns && _text?.Insert(e.Text) is true ? Response.Handled : Response.Ignored;

    public override Response KeyDown(KeyEventArgs e) {
        bool keyed = Shown.KeyboardOwner.IsSome;
        bool taken = (Owns || (HasFocus && e.Key is Keys.Tab)) && e.Stroke.Exists(held =>
            Sent(new InputEvent.Pressed(held.Key) { Modifiers = held.Modifiers, Repeated = _struck.Contains(e.Key) }));
        _struck = taken && HasFocus && !e.Application ? _struck.TryAdd(e.Key) : _struck;
        return !taken ? Response.Ignored : keyed && Shown.KeyboardOwner.IsNone ? Response.Release : Response.Handled;
    }

    public override Response KeyUp(KeyEventArgs e) {
        bool struck = _struck.Contains(e.Key);
        _struck = _struck.Remove(e.Key);
        return struck && e.Stroke.Exists(held => Sent(new InputEvent.Released(held.Key) { Modifiers = held.Modifiers })) ? Response.Handled : Response.Ignored;
    }

    // --- [CLEANUP]

    public void Dispose() => _ = Close(disposing: true);
}
