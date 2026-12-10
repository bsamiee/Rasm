using System.Globalization;
using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Rasm.UI.Automation;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Eto;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SceneView : Drawable {

    // --- [STATE]

    internal sealed class Backing(SKImageInfo format) : IDisposable {
        private Option<Bitmap> _held;

        internal Unit Blit(Graphics graphics, SKSurface surface, Size logical, float scale) {
            Size pixels = Size.Ceiling(logical * scale);
            if (pixels is { Width: <= 0 } or { Height: <= 0 }) return unit;
            Bitmap target = _held.Filter(bitmap => bitmap.Size == pixels).IfNone(() => Allocated(pixels));
            using (BitmapData data = target.Lock()) {
                (int reads, int rows, int last) = data.Flipped ? (pixels.Height, 1, pixels.Height - 1) : (1, pixels.Height, 0);
                Range(0, reads).ForAll(row => surface.ReadPixels(format.WithSize(pixels.Width, rows), data.Data + ((last - row) * data.ScanWidth), data.ScanWidth, 0, row));
            }
            graphics.ImageInterpolation = ImageInterpolation.None;
            graphics.DrawImage(target, new RectangleF(PointF.Empty, logical));
            return unit;
        }

        private Bitmap Allocated(Size pixels) {
            Dispose();
            Bitmap made = new(pixels, PixelFormat.Format32bppRgba);
            _held = made;
            return made;
        }

        public void Dispose() {
            _held.Iter(static bitmap => bitmap.Dispose());
            _held = None;
        }
    }

    private sealed record Placed(Panel Clip, PixelLayout Inner, Control Control);

    private sealed record Popped(Hosted.Popup Popup, Window Owner, SKImageInfo Format) : IDisposable {
        internal Drawable Surface { get; } = new();
        internal Backing Backing { get; } = new(Format);
        internal FloatingForm Form { get; } = new() { Owner = Owner, WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = false };

        public void Dispose() {
            Form.Close();
            Surface.Dispose();
            Form.Dispose();
            Backing.Dispose();
        }
    }

    private readonly SceneHost _host;
    private readonly StyleSheet _sheet;
    private readonly Action<Error> _faulted;
    private readonly SKImageInfo _format;
    private readonly Backing _backing;
    private readonly PixelLayout _layout = new();
    private readonly UITimer _frames;
    private PlacedControls<Placed> _controls;
    private HashMap<Seq<Key>, Popped> _popups;
    private Option<Func<Duration, IO<Unit>>> _ticking;

    public SceneView(StyleSheet sheet, TimeProvider clock, Duration frame, Action<Error> faulted, Seq<SKTypeface> embedded = default) {
        (_sheet, _faulted) = (sheet, faulted);
        using (Bitmap probe = new(1, 1, PixelFormat.Format32bppRgba))
        using (BitmapData data = probe.Lock())
            _format = new SKImageInfo(0, 0, (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul, SKColorSpace.CreateSrgb());
        _backing = new Backing(_format);
        _host = new SceneHost(new SceneBackend(_format, static info => SKSurface.Create(info) is { } made ? made : Fault.Of(UIReason.Refused, info), Invalidated, Linked) { Applied = Applied }, clock, embedded);
        _controls = new PlacedControls<Placed>(Added, Moved, Removed);
        _frames = new UITimer((_, _) => Run(_ticking.Map(tick => _host.Now.Bind(tick)).IfNone(IO.pure(unit)))) { Interval = frame.TotalSeconds };
        Content = _layout;
        CanFocus = true;
    }

    public Func<Hosted.Slot, Option<AutomationElement>, IO<Control>> Slotted { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Option<Mount> Current => _host.Current;

    // --- [SESSIONS]

    public IO<Unit> Show(View view) => _host.Show(view);

    private IO<Unit> Rehosted =>
        from theme in IO.lift(Projection.Themed)
        from hosted in _host.Rehost(new Host(new SKSize(Width, Height), theme, Visibility.Of(Visible, HasFocus), Parent is Window ? StyleRole.Window : StyleRole.Panel, CultureInfo.CurrentUICulture), _sheet)
        select hosted;

    private bool Received(InputEvent input) => _host.Now.Bind(now => _host.Receive(input, now)).RunSafe().IfFail(Faulted);

    private Unit Run(IO<Unit> effect) => effect.RunSafe().Match(Succ: static _ => unit, Fail: error => Faulted(error) switch { _ => unit });

    private bool Faulted(Error error) {
        _faulted(error);
        return false;
    }

    // --- [BACKEND]

    private IO<Unit> Invalidated(Seq<SKRectI> damage) =>
        IO.lift(() => {
            damage.Iter(rect => Invalidate(new Rectangle(rect.Left, rect.Top, rect.Width, rect.Height), invalidateChildren: false));
            return _popups.Values.ToSeq().Iter(static held => held.Surface.Invalidate());
        });

    private IO<Func<bool, IO<Unit>>> Linked(Func<Duration, IO<Unit>> tick) =>
        IO.lift(() => {
            _ticking = tick;
            return fun((bool animating) => IO.lift(() => Animated(animating)));
        });

    private Unit Animated(bool animating) {
        if (animating && !_frames.Started) _frames.Start();
        if (!animating && _frames.Started) _frames.Stop();
        return unit;
    }

    private IO<Unit> Applied(Mount mount) =>
        from next in _controls.Reconciled(mount)
        from shown in IO.lift(() => {
            _controls = next;
            Cursor = Projection.Pointer(mount.Cursor);
            ToolTip = mount.Help.ValueUnsafe();
            _popups = Reopened(mount);
            return unit;
        })
        select shown;

    // --- [CONTROLS]

    private IO<Placed> Added(Hosted.Slot slot, Option<AutomationElement> element) =>
        slot.Entry.Match(Some: text => IO.lift<Control>(() => Entry(slot.Path, text)), None: () => Slotted(slot, element)).Map(control => {
            PixelLayout inner = new();
            inner.Add(control, slot.ControlRect.Left, slot.ControlRect.Top);
            Placed placed = new(new Panel { Content = inner }, inner, control);
            _layout.Add(placed.Clip, slot.ClipRect.Left, slot.ClipRect.Top);
            return Sized(placed, slot);
        });

    private IO<Placed> Moved(Placed placed, Hosted.Slot slot) =>
        IO.lift(() => {
            _layout.Move(placed.Clip, slot.ClipRect.Left, slot.ClipRect.Top);
            placed.Inner.Move(placed.Control, slot.ControlRect.Left, slot.ControlRect.Top);
            (from text in slot.Entry from box in Optional(placed.Control as TextBox) where !string.Equals(box.Text, text.Content, StringComparison.Ordinal) select (Box: box, text.Content)).Iter(static held => held.Box.Text = held.Content);
            return Sized(placed, slot);
        });

    private IO<Unit> Removed(Placed placed) =>
        IO.lift(() => {
            _layout.Remove(placed.Clip);
            placed.Clip.Dispose();
            return unit;
        });

    private static Placed Sized(Placed placed, Hosted.Slot slot) {
        placed.Clip.Size = new Size(slot.ClipRect.Width, slot.ClipRect.Height);
        placed.Control.Size = new Size(slot.ControlRect.Width, slot.ControlRect.Height);
        return placed;
    }

    private TextBox Entry(Seq<Key> path, View.Text text) {
        TextBox box = new() { Text = text.Content, PlaceholderText = text.Placeholder.ValueUnsafe() };
        box.TextChanged += (_, _) => Edited(path, EditPhase.Step, box.Text);
        box.LostFocus += (_, _) => Edited(path, EditPhase.Commit, box.Text);
        box.KeyDown += (_, args) => {
            args.Handled = args.Key is Keys.Enter;
            if (args.Handled) Edited(path, EditPhase.Commit, box.Text);
        };
        return box;
    }

    private Unit Edited(Seq<Key> path, EditPhase phase, string value) =>
        Run(_controls.Controls.Find(path).Bind(static held => held.Slot.Entry).Bind(static text => text.Edited).Map(edited => edited(Edit.Of(phase, value))).IfNone(IO.pure(unit)));

    // --- [POPUPS]

    private HashMap<Seq<Key>, Popped> Reopened(Mount mount) {
        HashMap<Seq<Key>, Hosted.Popup> wanted = toHashMap(mount.Hosted.Choose(static hosted => Optional(hosted as Hosted.Popup)).Map(static popup => (popup.Path, popup)));
        _popups.Filter((path, _) => !wanted.ContainsKey(path)).Values.ToSeq().Iter(static held => held.Dispose());
        return wanted.Map((path, popup) => Framed(_popups.Find(path).Map(held => held with { Popup = popup }).IfNone(() => Opened(popup))));
    }

    private Popped Opened(Hosted.Popup popup) {
        Popped held = new(popup, ParentWindow, _format);
        held.Form.Content = held.Surface;
        held.Surface.Paint += (_, args) => Painted(Some(popup.Path), held.Surface, args.Graphics, held.Backing);
        held.Surface.MouseDown += (_, args) => args.Handled = Pointed(args, EditPhase.Begin, 1, Some(popup.Path));
        held.Surface.MouseMove += (_, args) => args.Handled = Pointed(args, EditPhase.Step, 0, Some(popup.Path));
        held.Surface.MouseUp += (_, args) => args.Handled = Pointed(args, EditPhase.Commit, 0, Some(popup.Path));
        held.Form.Show();
        return held;
    }

    private Popped Framed(Popped held) {
        held.Form.Location = Point.Round(PointToScreen(new PointF(held.Popup.Frame.Left, held.Popup.Frame.Top)));
        held.Form.ClientSize = Size.Ceiling(new SizeF(held.Popup.Frame.Width, held.Popup.Frame.Height));
        return held;
    }

    private bool Pointed(MouseEventArgs args, EditPhase phase, int clicks, Option<Seq<Key>> popup = default) =>
        popup.Match(Some: path => _popups.Find(path).Map(static held => held.Popup.Frame.Location), None: static () => Some(SKPoint.Empty))
            .Bind(origin => InputEvent.Pointed(Edit.Of(phase, new PointerSample(Projection.At(args.Location, origin))),
                args.Buttons.HasFlag(MouseButtons.Primary), args.Buttons.HasFlag(MouseButtons.Alternate), clicks, Projection.Modifiers(args.Modifiers)))
            .Exists(Received);

    // --- [DRAWING]

    private Unit Painted(Option<Seq<Key>> popup, Control surface, Graphics graphics, Backing target) =>
        Run(Optional(surface.ParentWindow).Map(static window => window.LogicalPixelSize)
            .Traverse(scale => _host.Paint(scale, popup).Map(drawn => drawn.Iter(held => target.Blit(graphics, held, surface.Size, scale))))
            .As()
            .Map(static _ => unit));

    protected override void OnPaint(PaintEventArgs e) {
        Painted(None, this, e.Graphics, _backing);
        base.OnPaint(e);
    }

    // --- [EVENTS]

    protected override void OnLoadComplete(EventArgs e) {
        base.OnLoadComplete(e);
        Run(Rehosted);
    }

    protected override void OnSizeChanged(EventArgs e) {
        base.OnSizeChanged(e);
        if (Loaded) Run(Rehosted);
    }

    protected override void OnThemeChanged(EventArgs e) {
        base.OnThemeChanged(e);
        Run(Rehosted);
    }

    protected override void OnGotFocus(EventArgs e) {
        base.OnGotFocus(e);
        Run(Rehosted);
    }

    protected override void OnLostFocus(EventArgs e) {
        base.OnLostFocus(e);
        Run(Rehosted);
    }

    protected override void OnMouseDown(MouseEventArgs e) {
        e.Handled = Pointed(e, EditPhase.Begin, 1);
        if (e.Handled && e.Buttons.HasFlag(MouseButtons.Primary)) CaptureMouse();
        base.OnMouseDown(e);
    }

    protected override void OnMouseDoubleClick(MouseEventArgs e) {
        e.Handled = Pointed(e, EditPhase.Begin, 2);
        base.OnMouseDoubleClick(e);
    }

    protected override void OnMouseMove(MouseEventArgs e) {
        e.Handled = Pointed(e, EditPhase.Step, 0);
        base.OnMouseMove(e);
    }

    protected override void OnMouseUp(MouseEventArgs e) {
        if (IsMouseCaptured && e.Buttons.HasFlag(MouseButtons.Primary)) ReleaseMouseCapture();
        e.Handled = Pointed(e, EditPhase.Commit, 0);
        base.OnMouseUp(e);
    }

    protected override void OnMouseLeave(MouseEventArgs e) {
        e.Handled = Received(new InputEvent.Hover(None));
        base.OnMouseLeave(e);
    }

    protected override void OnMouseWheel(MouseEventArgs e) {
        e.Handled = Received(new InputEvent.Scroll(Projection.At(e.Location, SKPoint.Empty), Edit.Of(EditPhase.Step, new Vector2(-e.Delta.Width, -e.Delta.Height) * SystemFonts.Default().LineHeight)) { Modifiers = Projection.Modifiers(e.Modifiers) });
        base.OnMouseWheel(e);
    }

    protected override void OnKeyDown(KeyEventArgs e) {
        e.Handled = Projection.Keyed(Current, e).Exists(Received);
        base.OnKeyDown(e);
    }

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        if (IsDisposed) return;
        if (disposing) {
            _frames.Dispose();
            Run(_controls.Released);
            _popups.Values.ToSeq().Iter(static held => held.Dispose());
            _backing.Dispose();
            _layout.Dispose();
            _host.Dispose();
        }
        base.Dispose(disposing);
    }
}
