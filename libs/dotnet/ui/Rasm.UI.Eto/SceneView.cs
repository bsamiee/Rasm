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

        internal Fin<Unit> Blit(Graphics graphics, SKSurface surface, RectangleF clip, Size logical, float scale) {
            Size pixels = Size.Max(new Size(1, 1), Size.Ceiling(logical * scale));
            SKRectI whole = SKRectI.Create(pixels.Width, pixels.Height);
            (Bitmap target, SKRectI stale) = _held.Filter(bitmap => bitmap.Size == pixels)
                .Map(bitmap => (bitmap, SKRectI.Intersect(whole, SKRectI.Ceiling(SKRect.Create(clip.X * scale, clip.Y * scale, clip.Width * scale, clip.Height * scale), outwards: true))))
                .IfNone(() => (Allocated(pixels), whole));
            return Fault.Unless(Copied(surface, target, stale), UIReason.Refused, pixels).Map(_ => {
                graphics.ImageInterpolation = ImageInterpolation.None;
                graphics.DrawImage(target, new RectangleF(PointF.Empty, logical));
                return unit;
            });
        }

        private bool Copied(SKSurface surface, Bitmap target, SKRectI stale) {
            using BitmapData data = target.Lock();
            int rows = data.Flipped ? 1 : stale.Height;
            return stale is not { Width: > 0, Height: > 0 } || Range(0, stale.Height / rows).ForAll(step => {
                int row = stale.Top + step;
                return surface.ReadPixels(format.WithSize(stale.Width, rows), data.Data + (data.Flipped ? target.Height - 1 - row : row) * (nint)data.ScanWidth + (nint)stale.Left * format.BytesPerPixel, data.ScanWidth, stale.Left, row);
            });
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
    private readonly Func<Control, Func<NodaTime.Duration, bool>, IO<Func<bool, IO<Unit>>>> _linked;
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly float _line = SystemFonts.Default().LineHeight;
    private PlacedControls<Placed> _controls;
    private HashMap<Seq<Key>, Popped> _popups;
    private Option<Styling.Theme> _theme;
    private Option<(CursorShape Cursor, Option<string> Help)> _pointed;
    private Option<Window> _window;

    public SceneView(StyleSheet sheet, TimeProvider clock, Func<Control, Func<NodaTime.Duration, bool>, IO<Func<bool, IO<Unit>>>> linked, Action<Error> faulted, Seq<SKTypeface> embedded = default) {
        (_sheet, _linked, _faulted) = (sheet, linked, faulted);
        using (Bitmap probe = new(1, 1, PixelFormat.Format32bppRgba))
        using (BitmapData data = probe.Lock())
            _format = new SKImageInfo(0, 0, (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul, SKColorSpace.CreateSrgb());
        _backing = new Backing(_format);
        _host = new SceneHost(new SceneBackend(_format, static info => Optional(SKSurface.Create(info)).ToFin(Fault.Of(UIReason.Refused, info)), Invalidated, Linked) { Applied = Applied }, clock, embedded);
        _controls = new PlacedControls<Placed>(Added, Moved, Removed);
        Content = _layout;
        CanFocus = true;
        EventHandler<EventArgs> rehosted = (_, _) => Run(Rehosted);
        EventHandler<EventArgs> rescaled = (_, _) => Invalidate();
        LoadComplete += rehosted;
        LoadComplete += (_, _) => {
            _window = Optional(ParentWindow);
            _window.Iter(window => window.LogicalPixelSizeChanged += rescaled);
        };
        UnLoad += (_, _) => {
            _window.Iter(window => window.LogicalPixelSizeChanged -= rescaled);
            _window = None;
        };
        ThemeChanged += (_, _) => {
            _theme = None;
            Run(Rehosted);
        };
        GotFocus += rehosted;
        LostFocus += rehosted;
        SizeChanged += (_, _) => Run(when(Loaded, Rehosted).As());
        Wired(this, None, _backing);
    }

    public Func<Hosted.Slot, Option<AutomationElement>, IO<Control>> Slotted { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Option<Mount> Current => _host.Current;

    // --- [SESSIONS]

    public IO<Unit> Show(View view) => _host.Show(view);

    private IO<Unit> Rehosted
        => from theme in IO.lift(() => _theme.ToFin(Errors.None).BindFail(static _ => Projection.Themed()))
           from kept in IO.lift(() => ignore(_theme = theme))
           from hosted in _host.Rehost(new Host(new SKSize(Width, Height), theme, Visibility.Of(Visible, HasFocus), Parent is Window ? StyleRole.Window : StyleRole.Panel, CultureInfo.CurrentUICulture), _sheet)
           select hosted;

    private bool Received(InputEvent input) => Run(_host.Now.Bind(now => _host.Receive(input, now)));

    private TValue Run<TValue>(IO<TValue> effect) where TValue : struct
        => effect.RunSafe().IfFail(error => {
            _faulted(error);
            return default;
        });

    // --- [BACKEND]

    private IO<Unit> Invalidated(Seq<SKRectI> damage)
        => IO.lift(() => {
            damage.Iter(rect => Invalidate(new Rectangle(rect.Left, rect.Top, rect.Width, rect.Height), invalidateChildren: false));
            _popups.Filter(held => damage.Exists(rect => held.Popup.Frame.IntersectsWith(rect))).Iter(static (_, held) => held.Surface.Invalidate());
        });

    private IO<Func<bool, IO<Unit>>> Linked(Func<NodaTime.Duration, IO<Unit>> tick)
        => from running in IO.lift(static () => Atom(value: false))
           from link in IO.lift(() => _linked(this, _ => {
               Run(_host.Now.Bind(tick));
               return running.Value;
           }).Run(_scope))
           select fun((bool animating) => IO.lift(() => running.Swap(_ => animating)).Bind(_ => link(animating)));

    private IO<Unit> Applied(Mount mount)
        => _controls.Reconciled(mount).Bind(next => IO.lift(() => {
            _controls = next;
            Some((mount.Cursor, mount.Help)).Filter(shown => _pointed != Some(shown)).Iter(shown => {
                _pointed = shown;
                Cursor = Projection.Pointer(shown.Cursor);
                ToolTip = shown.Help.ValueUnsafe();
            });
            _popups = Reopened(mount);
        }));

    // --- [CONTROLS]

    private IO<Placed> Added(Hosted.Slot slot, Option<AutomationElement> element)
        => slot.Entry.Match(Some: text => IO.lift<Control>(() => Entry(slot.Path, text)), None: () => Slotted(slot, element)).Bind(control => IO.lift(() => {
            PixelLayout inner = new();
            inner.Add(control, slot.ControlRect.Left, slot.ControlRect.Top);
            Placed placed = new(new Panel { Content = inner }, inner, control);
            _layout.Add(placed.Clip, slot.ClipRect.Left, slot.ClipRect.Top);
            return Sized(placed, slot);
        }));

    private IO<Placed> Moved(Placed placed, Hosted.Slot slot)
        => IO.lift(() => {
            _layout.Move(placed.Clip, slot.ClipRect.Left, slot.ClipRect.Top);
            placed.Inner.Move(placed.Control, slot.ControlRect.Left, slot.ControlRect.Top);
            (from text in slot.Entry from box in Optional(placed.Control as TextBox) where !string.Equals(box.Text, text.Content, StringComparison.Ordinal) select (Box: box, text.Content)).Iter(static held => held.Box.Text = held.Content);
            return Sized(placed, slot);
        });

    private IO<Unit> Removed(Placed placed)
        => IO.lift(() => {
            _layout.Remove(placed.Clip);
            placed.Clip.Dispose();
        });

    private static Placed Sized(Placed placed, Hosted.Slot slot) {
        placed.Clip.Size = new Size(slot.ClipRect.Width, slot.ClipRect.Height);
        placed.Control.Size = new Size(slot.ControlRect.Width, slot.ControlRect.Height);
        return placed;
    }

    private TextBox Entry(Seq<Key> path, View.Text text) {
        TextBox box = new() { Text = text.Content, PlaceholderText = text.Placeholder.ValueUnsafe() };
        box.TextChanged += (_, _) => Run(Edited(path, EditPhase.Step, box.Text));
        box.LostFocus += (_, _) => Run(Edited(path, EditPhase.Commit, box.Text));
        box.KeyDown += (_, args) => {
            args.Handled = args.Key is Keys.Enter;
            Run(when(args.Handled, Edited(path, EditPhase.Commit, box.Text)).As());
        };
        return box;
    }

    private IO<Unit> Edited(Seq<Key> path, EditPhase phase, string value)
        => _controls.Controls.Find(path).Bind(static held => held.Slot.Entry).Bind(static text => text.Edited).Traverse(edited => edited(Edit.Of(phase, value))).IgnoreF().As();

    // --- [POPUPS]

    private HashMap<Seq<Key>, Popped> Reopened(Mount mount) {
        HashMap<Seq<Key>, Hosted.Popup> wanted = toHashMap(mount.Hosted.OfType<Hosted.Popup>().Select(static popup => (popup.Path, popup)));
        _popups.Filter((path, _) => !wanted.ContainsKey(path)).Iter(static (_, held) => held.Dispose());
        return wanted.Map((path, popup) => Framed(_popups.Find(path).Map(held => held with { Popup = popup }).IfNone(() => Opened(popup))));
    }

    private Popped Opened(Hosted.Popup popup) {
        Popped held = new(popup, ParentWindow, _format);
        held.Form.Content = Wired(held.Surface, Some(popup.Path), held.Backing);
        held.Form.Show();
        return held;
    }

    private Popped Framed(Popped held) {
        Some(Point.Round(PointToScreen(new PointF(held.Popup.Frame.Left, held.Popup.Frame.Top)))).Filter(at => held.Form.Location != at).Iter(at => held.Form.Location = at);
        Some(Size.Ceiling(new SizeF(held.Popup.Frame.Width, held.Popup.Frame.Height))).Filter(size => held.Form.ClientSize != size).Iter(size => held.Form.ClientSize = size);
        return held;
    }

    // --- [SURFACES]

    private Drawable Wired(Drawable surface, Option<Seq<Key>> popup, Backing backing) {
        surface.Paint += (_, args) => Run(Optional(surface.ParentWindow).Map(static window => window.LogicalPixelSize)
            .Traverse(scale => _host.Paint(scale, popup).Bind(drawn => IO.lift(drawn.Traverse(held => backing.Blit(args.Graphics, held, args.ClipRectangle, surface.Size, scale)).As())))
            .As());
        surface.MouseDown += (_, args) => {
            args.Handled = Pointed(popup, EditPhase.Begin, 1, args);
            Run(when(args.Handled && args.Buttons.HasFlag(MouseButtons.Primary), IO.lift(() => ignore(surface.CaptureMouse()))).As());
        };
        surface.MouseDoubleClick += (_, args) => args.Handled = Pointed(popup, EditPhase.Begin, 2, args);
        surface.MouseMove += (_, args) => args.Handled = Pointed(popup, EditPhase.Step, 0, args);
        surface.MouseUp += (_, args) => {
            Run(when(surface.IsMouseCaptured && args.Buttons.HasFlag(MouseButtons.Primary), IO.lift(surface.ReleaseMouseCapture)).As());
            args.Handled = Pointed(popup, EditPhase.Commit, 0, args);
        };
        surface.MouseLeave += (_, args) => args.Handled = Received(new InputEvent.Hover(None));
        surface.MouseWheel += (_, args) => args.Handled = Origin(popup).Map(InputEvent (origin) => new InputEvent.Scroll(Projection.At(args.Location, origin),
            Edit.Of(EditPhase.Step, new Vector2(-args.Delta.Width, -args.Delta.Height) * _line)) { Modifiers = Projection.Modifiers(args.Modifiers) }).Exists(Received);
        surface.KeyDown += (_, args) => args.Handled = Projection.Keyed(Current, args).Exists(Received);
        return surface;
    }

    private bool Pointed(Option<Seq<Key>> popup, EditPhase phase, int clicks, MouseEventArgs args)
        => Origin(popup).Bind(origin => InputEvent.Pointed(Edit.Of(phase, new PointerSample(Projection.At(args.Location, origin))),
                args.Buttons.HasFlag(MouseButtons.Primary), args.Buttons.HasFlag(MouseButtons.Alternate), clicks, Projection.Modifiers(args.Modifiers)))
            .Exists(Received);

    private Option<SKPoint> Origin(Option<Seq<Key>> popup)
        => popup.Match(Some: path => _popups.Find(path).Map(static held => held.Popup.Frame.Location), None: static () => Some(SKPoint.Empty));

    // --- [RELEASE]

    protected override void Dispose(bool disposing)
        => when(!IsDisposed, when(disposing, IO.lift(Release)).As().Bind(_ => IO.lift(() => base.Dispose(disposing)))).As().Run();

    private void Release() {
        Run(_controls.Released);
        _popups.Iter(static (_, held) => held.Dispose());
        _backing.Dispose();
        _layout.Dispose();
        _host.Dispose();
        _scope.Dispose();
    }
}
