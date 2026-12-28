using System.ComponentModel;
using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Tooltip;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Eto;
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
    : Responses, IResponsive, IDisposable where TState : notnull {
    private sealed record Opened(EnvIO Scope, CanvasHost Host, InterfaceSession<TState> Session, RasterSurface Raster);

    private readonly FontCollection _fonts = CanvasAppearance.Typography();
    private RectangleF _box;
    private (SKPoint Offset, SizeF Size) _seen;
    private Option<PointerButton> _pressed;
    [Description("Keys held down, apart from those under Command, as a Mac tells of no release there")]
    private HashSet<Keys> _struck;
    private Option<EtoTextInput> _text;
    private Canvas? _canvas;
    private Context? _drawing;
    private ObjectSolutionState? _openedAt;
    private Opened? _opened;
    private Option<Error> _error;
    private bool _disposed;
    private bool _dirty = true;

    public Responses Responder => this;

    private Presentation Shown => _opened?.Host.Shown ?? Presentation.Empty;

    // --- [LIFECYCLE]

    private IO<HostAppearance> Styled(Canvas canvas, ShadeState state)
        => EtoAppearance.Read(canvas, _fonts).Map(platform => CanvasAppearance.Of(platform, canvas.Skin, state));

    private IO<Unit> Watch(Canvas canvas, CanvasHost host) {
        return from watched in Scopes.Acquired(EtoAppearance.Watch(canvas, IO.lift(() => ShadeState.Of(owner, canvas)).Bind(Restyled)))
               from themed in CanvasAppearance.Watch(canvas, owner).Within(Restyled)
               from gained in HostEvent.Of(handler => GotFocus += handler, handler => GotFocus -= handler).Within(_ => IO.lift(Typing))
               from resumed in when(HasFocus, IO.lift(Typing)).As()
               from lost in HostEvent.Of(handler => LostFocus += handler, handler => LostFocus -= handler).Within(_ => IO.lift(Cleared))
               from swapped in CanvasOperations.DocumentChanged(canvas).Within(_ => IO.lift(() =>
                   ReferenceEquals(canvas, _canvas) && canvas.Document != owner.Document ? Close() : unit), Delivery.Posted)
               select unit;

        IO<Unit> Restyled(ShadeState state) => Styled(canvas, state).Bind(appearance => host.Send(appearance)).Map(static _ => unit);

        void Typing() {
            Ended();
            _text = new EtoTextInput(canvas, () => Shown.Entering, Sent, (pane, area) => Shown.Find(pane).Map(shown => canvas.Map(
                new RectangleF(_box.Left + shown.Frame.Left + area.Left, _box.Top + shown.Frame.Top + area.Top, area.Width, area.Height), CoordinateSystem.Content, CoordinateSystem.Control)));
            _ = _text.Iter(static text => ignore(text.Follow()));
        }
    }

    public void Dispose() {
        try {
            _ = Close();
        } finally {
            _disposed = true;
            _fonts.Dispose();
        }
    }

    private Unit Close() {
        EnvIO? scope = _opened?.Scope;
        try {
            Cleared();
        } finally {
            _opened = null;
            try {
                scope?.Dispose();
            } finally {
                (_pressed, _canvas, _openedAt, _error, _dirty) = (None, null, null, None, true);
            }
        }

        return unit;
    }

    private bool Attached => !_disposed && _canvas?.Document is { } document && ReferenceEquals(owner.Document, document);

    private Unit Open(Canvas canvas, Stage stage) {
        _ = Close();
        (_canvas, _openedAt) = (canvas, owner.State);
        _ = Session.Run(Scopes.Transfer(
            static () => EnvIO.New(token: CancellationToken.None),
            scope => (
                from state in IO.lift(source)
                from appearance in Styled(canvas, ShadeState.Of(owner, canvas))
                from host in Scopes.Acquired(IO.lift(() => new CanvasHost(appearance, clock) {
                    Invalidated = Redraw,
                    Presented = _ => ignore(_text.Iter(static text => ignore(text.Follow()))),
                    Requested = Requested,
                }))
                from sized in host.Send(stage)
                let start = declaration.Start.IfNone(() => new Key.Named(owner.Nomen.Name))
                from session in Scopes.Acquired(declaration.Open(host, state, clock, StateSource.Held(new SessionLayout(start))))
                from raster in Scopes.Acquired(IO.lift(static () => new RasterSurface()))
                from watched in Watch(canvas, host)
                select new Opened(scope, host, session, raster)).Scoped(Some(scope))))
            .Match(Succ: opened => ignore(_opened = opened), Fail: error => ignore(_error = Some(error)));
        return unit;
    }

    private void Ended() {
        Option<EtoTextInput> text = _text;
        _text = None;
        _ = text.Iter(static held => held.Dispose());
    }

    private void Cleared() {
        Ended();
        _struck = [];
        _ = _pressed.Iter(button => Sent(new InputEvent.Pointer(EditPhase.Cancel, SKPoint.Empty, button, 0)));
        _ = Shown.KeyboardOwner.Iter(_ => Sent(new InputEvent.Unfocused()));
        _pressed = None;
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

    [Description("Holds pixels for the whole box, or for what the view shows of it where the box is the larger of the two")]
    private Fin<Unit> Painted(Opened live, Context context, RectangleF box, Stage stage) {
        RectangleF view = _canvas?.VisibleFrame ?? box;
        RectangleF shown = box.Width > view.Width || box.Height > view.Height ? RectangleF.Intersect(box, view) : box;
        (SKPoint Offset, SizeF Size) seen = (Local(shown.Location), shown.Size);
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

    private void Redraw() {
        _dirty = true;
        if (_drawing is { } context) context.Invalidate();
        else _canvas?.ScheduleRedraw();
    }

    private static Unit DrawError(Graphics graphics, Skin skin, Shade shade, RectangleF box, Error error) {
        graphics.FillRectangle(shade.Apex, box);
        using SolidBrush ink = new(skin.Messaging.Error);
        graphics.DrawText(skin.Shape.FontWord, ink, box, error.Message);
        return unit;
    }

    // --- [REQUESTS]

    private IO<Unit> Requested(HostRequest request)
        => request switch {
            HostRequest.Copy copy => IO.lift(() => EtoTransfer.Copy(copy.Transfer)),
            HostRequest.Paste paste => IO.lift(static () => EtoTransfer.Read(Clipboard.Instance)).Bind(read => read.Map(paste.Answer).IfNone(unitIO)),
            HostRequest.Browse browse => IO.lift(() => Application.Instance.AsyncInvoke(() => Optional(_canvas).Filter(_ => Attached)
                .Bind(canvas => canvas.Browse(browse.Rules, browse.Current)).Iter(path => ignore(Session.Run(browse.Answer(path)))))),
            HostRequest.Drag or HostRequest.Announce or HostRequest.Haptic => unitIO,
        };

    // --- [INPUT]

    public Cursor? CursorAt(PointF local) => Shown.Hit(new SKPoint(local.X, local.Y), Touches.None).Map(_ => Shown.Cursor.Cursor).ValueUnsafe();

    public bool ShowTooltipAt(PointF _) => _error.Exists(error => {
        Frame.Show(owner.Icon, owner.Nomen.Name, error.Message, errors: true);
        return true;
    });

    private SKPoint Local(PointF point) => new(point.X - _box.Left, point.Y - _box.Top);

    private bool Sent(InputEvent input) => Attached && _opened is { } live && Session.Run(live.Host.Send(input)).IfFail(alternative: false);

    private bool Owns => Shown.KeyboardOwner.IsSome || _opened is { Host.Dragging: true };

    private Response Pressed(ResponseMouseArgs args, int clicks) {
        if (_pressed.IsSome) return Response.Handled;
        _pressed = args.Buttons.Button.Filter(button => Sent(Pointer(EditPhase.Begin, args, button, clicks)));
        return _pressed.IsSome ? Response.Capture : Response.Ignored;
    }

    private Response Moved(EditPhase phase, ResponseMouseArgs args) {
        Option<PointerButton> held = _pressed;
        _ = held.Iter(button => Sent(Pointer(phase, args, button, 0)));
        _pressed = phase == EditPhase.Commit ? None : held;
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
        => Sent(new InputEvent.Rotate(e.IsNewGesture ? EditPhase.Begin : EditPhase.Step, Local(e.ContentLocation), float.DegreesToRadians(e.Rotation)))
            ? Response.Handled : Response.Ignored;

    public override Response TextInput(TextInputEventArgs e) => Owns && _text.Exists(text => text.Insert(e.Text)) ? Response.Handled : Response.Ignored;

    public override Response KeyDown(KeyEventArgs e) {
        bool keyed = Shown.KeyboardOwner.IsSome;
        bool taken = e.Stroke.Exists(held => (Owns || (HasFocus && held.Key is ConsoleKey.Tab))
            && Sent(new InputEvent.Pressed(held.Key) { Modifiers = held.Modifiers, Repeated = _struck.Contains(e.Key) }));
        _struck = taken && !e.Application ? _struck.TryAdd(e.Key) : _struck;
        return !taken ? Response.Ignored : keyed && Shown.KeyboardOwner.IsNone ? Response.Release : Response.Handled;
    }

    public override Response KeyUp(KeyEventArgs e) {
        bool struck = _struck.Contains(e.Key);
        _struck = _struck.Remove(e.Key);
        return struck && e.Stroke.Exists(held => Sent(new InputEvent.Released(held.Key) { Modifiers = held.Modifiers })) ? Response.Handled : Response.Ignored;
    }
}
