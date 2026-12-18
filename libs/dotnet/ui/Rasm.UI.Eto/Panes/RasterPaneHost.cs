using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Input;
using Rasm.UI.Eto.Styling;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Eto.Panes;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed partial class RasterPaneHost : IPaneHost {

    // --- [STATE]

    internal sealed class Backing(SKImageInfo format) : IDisposable {
        private Option<Bitmap> _held;

        internal Fin<Unit> Drawn(Graphics graphics, Action<SKCanvas> paint, RectangleF clip, Size logical, float scale) {
            if (logical.Width <= 0 || logical.Height <= 0) return unit;
            Size pixels = Size.Ceiling(logical * scale);
            SKRectI whole = SKRectI.Create(pixels.Width, pixels.Height);
            (Bitmap target, SKRectI stale) = _held.Filter(bitmap => bitmap.Size == pixels)
                .Map(bitmap => (bitmap, SKRectI.Intersect(whole,
                    SKRectI.Ceiling(SKRect.Create(clip.X * scale, clip.Y * scale, clip.Width * scale, clip.Height * scale), outwards: true))))
                .IfNone(() => {
                    Bitmap made = new(pixels, PixelFormat.Format32bppRgba);
                    _held.Iter(static bitmap => bitmap.Dispose());
                    _held = made;
                    return (made, whole);
                });
            return Rastered(target, format, stale, scale, paint).Map(_ => {
                graphics.ImageInterpolation = ImageInterpolation.None;
                graphics.DrawImage(target, new RectangleF(PointF.Empty, logical));
                return unit;
            });
        }

        public void Dispose() {
            _held.Iter(static bitmap => bitmap.Dispose());
            _held = None;
        }
    }

    private sealed record Placed(Panel Clip, PixelLayout Inner, Control Control);

    private sealed record Owned(FloatingForm Form, Drawable Surface, PixelLayout Layout, Backing Backing) : IDisposable {
        public void Dispose() {
            Form.Close();
            Layout.Dispose();
            Surface.Dispose();
            Form.Dispose();
            Backing.Dispose();
        }
    }

    private sealed record Pane(int Order, PlacedControls<Placed> Controls) {
        internal Option<Key> Region { get; init; }
        internal SKRect Frame { get; init; }
        internal SKRect Clip { get; init; }
        internal float Opacity { get; init; } = 1f;
        internal Option<Painting> Painting { get; init; }
        internal Seq<TouchShape> Touches { get; init; }
        internal Seq<BackdropShape> Backdrops { get; init; }
        internal bool Live { get; init; }
        internal Option<AccessibilityTree> Spoken { get; init; }
        internal Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, Option<TextSession>, HashSet<Key>, Unit> Spoke, Action Released)> Provider { get; init; }
        internal Option<Owned> Window { get; init; }
    }

    private static readonly Seq<(MouseButtons Held, PointerButton Button)> s_buttons = [
        (MouseButtons.Primary, PointerButton.Primary),
        (MouseButtons.Alternate, PointerButton.Secondary),
        (MouseButtons.Middle, PointerButton.Auxiliary),
    ];
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();

    private readonly TimeProvider _clock;
    private readonly EnvIO _scope = EnvIO.New(token: CancellationToken.None);
    private readonly SKImageInfo _format;
    private readonly Backing _backing;
    private readonly Painter _painter;
    private readonly PixelLayout _layout = new();
    private readonly EventHandler _rendered;
    private readonly string _kind = Guid.NewGuid().ToString();
    private readonly float _line = SystemFonts.Default().LineHeight;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HashMap<Key, Pane> _panes;
    private Option<(Window Main, HashMap<Key, (Window Owner, RectangleF Frame)> Regions, SKRect Bounds)> _covered;
    private Option<Window> _window;
    private Option<TextSession> _session;
    private Option<(string Id, Transfer Value)> _copied;
    private Option<(string Id, Transfer Value, Option<Bitmap> Preview)> _dragged;
    private HashMap<Keys, (Key Pane, KeyName Name)> _down;
    private Option<Key> _focused;
    private Option<Key> _hovered;
    private Option<Key> _pressed;
    private Option<(Option<Key> Window, PointF At)> _pointed;
    private int _next;
    private bool _frames;
    private bool _disposed;

    public RasterPaneHost(TimeProvider clock) {
        _clock = clock;
        using (Bitmap probe = new(1, 1, PixelFormat.Format32bppRgba))
        using (BitmapData data = probe.Lock())
            _format = new SKImageInfo(0, 0, (data.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888,
                data.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul, s_srgb);
        _backing = new Backing(_format);
        _painter = new Painter(new PaintDevice.Raster(), _format, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        _rendered = (_, _) => Ticked();
        Docked = Wired(new Drawable { Content = _layout, CanFocus = true }, None, _backing);
        EventHandler<EventArgs> staged = (_, _) => Staged();
        Docked.LoadComplete += (_, _) => {
            _window = Optional(Docked.ParentWindow);
            _window.Iter(window => window.LogicalPixelSizeChanged += staged);
            Staged();
        };
        Docked.UnLoad += (_, _) => {
            _window.Iter(window => window.LogicalPixelSizeChanged -= staged);
            _window = None;
            Staged();
        };
        Docked.Shown += staged;
        ignore(use(
                () => {
                    Application.Instance.IsActiveChanged += staged;
                    return staged;
                },
                static held => Application.Instance.IsActiveChanged -= held)
            .Bind(_ => use(EtoAppearance.Watch(Docked, EtoAppearance.Read(Docked, Shaping).Bind(read => IO.lift(() => ignore(Sent(new HostSignal.Appeared(read))))))))
            .Run(_scope));
    }

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.pure<Control>(new Panel());

    public Drawable Docked { get; }

    public Shaping Shaping { get; } = new();

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(Measured);

    public IO<HostAppearance> Appearance => EtoAppearance.Read(Docked, Shaping);

    public IO<Unit> Cover(Window main, HashMap<Key, (Window Owner, RectangleF Frame)> regions)
        => IO.lift(() => {
            _covered = regions switch {
                { IsEmpty: true } => None,
                _ => Some((main, regions, Spanned(toSeq(regions.Values).Filter(region => region.Owner.NativeHandle == main.NativeHandle).Map(static region => region.Frame) switch {
                    { IsEmpty: true } => toSeq(regions.Values).Map(static region => region.Frame),
                    var owned => owned,
                }, SKPoint.Empty))),
            };
            Floated.Iter(held => ignore(Framed(held.Pane, held.Window)));
            return Staged();
        });

    private Option<Window> Owner(Option<Key> region)
        => region.Bind(key => _covered.Bind(held => held.Regions.Find(key))).Map(static held => held.Owner)
            || _covered.Map(static held => held.Main) || Optional(Docked.ParentWindow);

    private static SKRect Spanned(Seq<RectangleF> frames, SKPoint origin)
        => frames.Select(frame => SKRect.Create(frame.X - origin.X, frame.Y - origin.Y, frame.Width, frame.Height)).Aggregate(SKRect.Union);

    private Seq<(Pane Pane, Owned Window)> Floated => toSeq(_panes.Values).Choose(static pane => pane.Window.Map(window => (pane, window)));

    private SKPoint Screened => Docked.Loaded switch { true => At(Docked.PointToScreen(PointF.Empty), SKPoint.Empty), false => SKPoint.Empty };

    private SKPoint Origin => _covered.Map(static held => held.Bounds.Location).IfNone(() => Screened);

    private SKPoint Shift => Origin - Screened;

    private Stage Measured() {
        SKRect docked = SKRect.Create(Screened, new SKSize(Docked.Width, Docked.Height));
        Option<Window> owner = Owner(None);
        HashMap<nint, SKRect> bounds = _covered.Map(static covered =>
            toHashMap(covered.Regions.Values.Where(region => region.Owner.NativeHandle != covered.Main.NativeHandle)
                .GroupBy(static region => region.Owner.NativeHandle)
                .Select(group => (group.Key, Spanned(toSeq(group.Select(static region => region.Frame)), covered.Bounds.Location))))).IfNone([]);
        return new Stage(
            _covered.Map(static held => SKRect.Create(held.Bounds.Size)).IfNone(SKRect.Create(docked.Size)),
            owner.Map(static window => window.LogicalPixelSize).IfNone(static () => Screen.PrimaryScreen.LogicalPixelSize)) {
            Panel = _covered.Bind(held => PaneHost.Edged(held.Bounds, docked)),
            Regions = _covered.ToSeq().Bind(held => toSeq(held.Regions.AsIterable()).Map(region =>
                new StageRegion(region.Key, Spanned([region.Value.Frame], held.Bounds.Location)) {
                    Window = bounds.Find(region.Value.Owner.NativeHandle),
                })).Strict(),
            Window = Docked.Parent is Window,
            Activity = (
                _covered.IsSome || (Docked.Loaded && Docked.Visible),
                Application.Instance.IsActive && ((owner.ToSeq() + _covered.ToSeq()
                    .Bind(static held => toSeq(held.Regions.Values).Map(static region => region.Owner))).Exists(static window => window.HasFocus)
                    || Floated.Exists(static held => held.Window.Form.HasFocus))) switch {
                        (false, _) => Activity.Hidden,
                        (true, false) => Activity.Inactive,
                        (true, true) => Activity.Active,
                    },
        };
    }

    private (Drawable Surface, PixelLayout Layout, SKPoint Local) Seated(Pane pane)
        => pane.Window.Match(
            Some: static window => (window.Surface, window.Layout, SKPoint.Empty),
            None: () => (Docked, _layout, pane.Frame.Location + Shift));

    private Seq<(Pane Pane, SKPoint Local)> Surfaced(Option<Key> window)
        => window.Match(
            Some: key => _panes.Find(key).ToSeq().Map(static pane => (pane with { Clip = pane.Frame, Opacity = 1f }, SKPoint.Empty)),
            None: () => toSeq(_panes.Values.Where(static pane => pane.Window.IsNone).OrderBy(static pane => pane.Order)).Map(pane => (pane, pane.Frame.Location + Shift)));

    private Unit Framed(Pane pane, Owned window) {
        SKPoint origin = Origin;
        Owner(pane.Region).Filter(owner => Optional(window.Form.Owner).ForAll(held => held.NativeHandle != owner.NativeHandle)).Iter(owner => window.Form.Owner = owner);
        window.Form.Bounds = Rectangle.Round(new RectangleF(origin.X + pane.Frame.Left, origin.Y + pane.Frame.Top, pane.Frame.Width, pane.Frame.Height));
        window.Form.Opacity = pane.Opacity;
        return unit;
    }

    private Unit Invalidated(Pane pane, Seq<SKRect> areas) {
        (Drawable surface, _, SKPoint local) = Seated(pane);
        return areas.Iter(area => surface.Invalidate(Rectangle.Ceiling(new RectangleF(area.Left
            + local.X, area.Top + local.Y, area.Width, area.Height)), invalidateChildren: false));
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => ignore(_answer = answer));

    public IO<Unit> Run(bool frames)
        => IO.lift(() => frames != _frames).Bind(changed => when(changed, IO.lift(() => ignore(_frames = frames))
            .Bind(_ => EtoAppearance.Wpf(Docked) ? Rendered(frames) : when(frames, IO.lift(Kicked)).As())).As());

    [SupportedOSPlatform("windows")]
    private IO<Unit> Rendered(bool frames)
        => frames
            ? IO.lift(() => { System.Windows.Media.CompositionTarget.Rendering += _rendered; })
            : IO.lift(() => { System.Windows.Media.CompositionTarget.Rendering -= _rendered; });

    private void Kicked() => Docked.Invalidate(new Rectangle(Point.Empty, new Size(1, 1)), invalidateChildren: false);

    private bool Sent(HostSignal signal) => _answer(signal).RunSafe().IfFail(alternative: false);

    private Unit Staged() => ignore(Sent(new HostSignal.Staged(Measured())));

    private Unit Ticked() => ignore(Sent(new HostSignal.Ticked(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L)))));

    // --- [CHANGES]

    public IO<Unit> Apply(Seq<PaneChange> changes) => changes.FoldM(unit, (_, change) => Applied(change));

    private Fin<Pane> Found(Key key) => _panes.Find(key).ToFin(Fault.Of(UIReason.Missing, key));

    private IO<Unit> Applied(PaneChange change)
        => change switch {
            PaneChange.Opened opened => IO.lift(() => Opened(opened)),
            PaneChange.Moved moved => Changed(moved.Pane, pane => pane with {
                Region = moved.Region,
                Frame = moved.Frame,
                Clip = moved.Clip,
                Opacity = moved.Opacity,
            }, (prior, next) => next.Window.Match(
                Some: window => Framed(next, window),
                None: () => Seq(prior, next).Iter(pane => ignore(Invalidated(pane, [SKRect.Create(pane.Frame.Size)])))))
                .Bind(_ => Spoke(moved.Pane, [])),
            PaneChange.Painted painted => Changed(painted.Pane, pane => pane with { Painting = painted.Painting }, (_, next) => Invalidated(next, painted.Damage switch {
                { IsEmpty: true } => [painted.Painting.Bounds],
                var damage => damage,
            })),
            PaneChange.Backed backed => Changed(
                backed.Pane,
                pane => pane with { Backdrops = backed.Shapes, Live = pane.Window.Exists(window => EtoAppearance.Wpf(window.Form) && Backdropped(window.Form, backed.Shapes)) },
                (_, next) => Invalidated(next, [SKRect.Create(next.Frame.Size)])),
            PaneChange.Touchable touchable => Changed(touchable.Pane, pane => pane with { Touches = touchable.Shapes }, static (_, _) => unit),
            PaneChange.Spoken spoken => Changed(spoken.Pane, pane => pane with { Spoken = spoken.Tree }, static (_, _) => unit).Bind(_ => Spoke(spoken.Pane, spoken.Notices)),
            PaneChange.Placed placed => IO.lift(() => Found(placed.Pane))
                .Bind(pane => pane.Controls.Reconciled(placed, pane.Spoken))
                .Bind(controls => Changed(placed.Pane, pane => pane with { Controls = controls }, static (_, _) => unit))
                .Bind(_ => Spoke(placed.Pane, [])),
            PaneChange.Pointing pointing => IO.lift(() => Floated.Map(static held => held.Window.Surface).Add(Docked).Iter(surface => surface.Cursor = Pointer(pointing.Cursor))),
            PaneChange.Entering entering => Directed(entering.Session.Map(static session => session.Pane), () => _session = entering.Session),
            PaneChange.Lifted lifted => IO.lift(() => Found(lifted.Pane).Bind(pane => Lifted(pane, lifted))),
            PaneChange.Focused focused => Directed(focused.Pane, () => _focused = focused.Pane),
            PaneChange.Closed closed => IO.lift(() => Found(closed.Pane).Map(pane => {
                _pressed.Filter(key => key == closed.Pane).Iter(_ => Released(Seated(pane).Surface));
                _session = _session.Filter(session => session.Pane != closed.Pane);
                _down = _down.Filter((_, key) => key.Pane != closed.Pane);
                _panes = _panes.Remove(closed.Pane);
                (_hovered, _pressed, _focused) = (_hovered.Filter(key => key != closed.Pane),
                    _pressed.Filter(key => key != closed.Pane), _focused.Filter(key => key != closed.Pane));
                return pane;
            })).Bind(pane => pane.Controls.Released.Ensuring(IO.lift(() => pane.Provider.Iter(static provider => provider.Released()))).Ensuring(IO.lift(() => pane.Window.Match(
                Some: static window => {
                    window.Dispose();
                    return unit;
                },
                None: () => Invalidated(pane, [SKRect.Create(pane.Frame.Size)]))))),
            PaneChange.Copied copied => IO.lift(() => {
                Clipboard.Instance.Clear();
                string id = Guid.NewGuid().ToString();
                Written(Clipboard.Instance, id, copied.Transfer);
                _copied = (id, copied.Transfer);
            }),
            PaneChange.Pasting pasting => Requested(pasting.Pane, () => Read(Clipboard.Instance).Map(static InputEvent (transfer) => new InputEvent.Pasted(transfer))),
            PaneChange.Browsing browsing => Requested(browsing.Pane, () => new InputEvent.Picked(browsing.Field, browsing.Rules.Choice.Switch(
                (Host: this, Asked: browsing),
                open: static state => state.Host.Filed(new OpenFileDialog(), state.Asked),
                save: static state => state.Host.Filed(new SaveFileDialog(), state.Asked),
                folder: static state => state.Host.Foldered(state.Asked)))),
        };

    private IO<Unit> Requested(Key key, Func<Option<InputEvent>> read)
        => IO.lift(() => Found(key).Map(pane => {
            Application.Instance.AsyncInvoke(() => _panes.Find(key).Filter(held => held.Order == pane.Order)
                .Bind(_ => read()).Iter(input => ignore(Sent(new HostSignal.Received(key, input)))));
            return unit;
        }));

    private IO<Unit> Directed(Option<Key> pane, Action update)
        => IO.lift(() => pane.Traverse(Found).As().Map(_ => {
            update();
            return Focusing(_session.Map(static session => session.Pane) || _focused);
        }));

    private IO<Unit> Spoke(Key key, Seq<AccessibilityNotice> notices)
        => IO.lift(() => (from pane in _panes.Find(key)
                          from provider in pane.Provider
                          from tree in pane.Spoken
                          select provider.Spoke(SKRect.Create(Seated(pane).Local, pane.Frame.Size), tree, notices, _session, toHashSet(pane.Controls.Controls.Keys))).IfNone(unit));

    private IO<Unit> Changed(Key key, Func<Pane, Pane> change, Func<Pane, Pane, Unit> shown)
        => IO.lift(() => Found(key).Map(prior => {
            Pane next = change(prior);
            _panes = _panes.SetItem(key, next);
            return shown(prior, next);
        }));

    private Fin<Unit> Opened(PaneChange.Opened opened)
        => Fault.Unless(!_panes.ContainsKey(opened.Pane), UIReason.Repeated, opened.Pane).Bind(_ => opened.Plane.Switch(
            (Host: this, Opened: opened),
            docked: static state => state.Host.Kept(state.Opened, None),
            above: static state => state.Host.Windowed(state.Opened),
            window: static state => state.Host.Windowed(state.Opened),
            framed: static Fin<Unit> (state) => Fault.Of(UIReason.Refused, state.Opened.Plane)));

    private Fin<Unit> Kept(PaneChange.Opened opened, Option<Owned> window) {
        _panes = _panes.Add(opened.Pane, new Pane(_next++, Placing(opened.Pane)) {
            Window = window,
            Provider = EtoAppearance.Wpf(Docked)
                ? WpfAccessibility.Provided(window.Map(static held => held.Layout).IfNone(_layout),
                    input => Sent(new HostSignal.Received(opened.Pane, input)), () => Focusing(Some(opened.Pane)))
                : None,
        });
        return unit;
    }

    private Fin<Unit> Windowed(PaneChange.Opened opened)
        => Owner(None).ToFin(Fault.Of(UIReason.Refused, opened.Pane)).Bind(owner => {
            Backing backing = new(_format);
            PixelLayout layout = new();
            Drawable surface = Wired(new Drawable { Content = layout, CanFocus = true }, opened.Pane, backing);
            FloatingForm form = new() { Owner = owner, WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = false, Content = surface };
            form.Closed += (_, _) => _panes.Find(opened.Pane).Iter(_ => ignore(Sent(new HostSignal.Closed(opened.Pane))));
            form.Show();
            return Kept(opened, new Owned(form, surface, layout, backing));
        });

    private Unit Focusing(Option<Key> pane)
        => pane.Bind(_panes.Find).Match(
            Some: held => {
                held.Window.Iter(static window => window.Form.Focus());
                Seated(held).Surface.Focus();
                return unit;
            },
            None: () => Floated.Find(static held => held.Window.Form.HasFocus).Bind(held => Owner(held.Pane.Region)).Iter(static owner => owner.Focus()));

    // --- [WINDOWS]

    private enum DWMWINDOWATTRIBUTE {
        WINDOW_CORNER_PREFERENCE = 33,
        SYSTEMBACKDROP_TYPE = 38,
    }

    private enum DWM_SYSTEMBACKDROP_TYPE {
        NONE = 1,
        TRANSIENTWINDOW = 3,
    }

    private enum DWM_WINDOW_CORNER_PREFERENCE {
        DONOTROUND = 1,
        ROUND = 2,
        ROUNDSMALL = 3,
    }

    private static readonly Seq<(float Radius, DWM_WINDOW_CORNER_PREFERENCE Corner)> s_corners = [
        (0f, DWM_WINDOW_CORNER_PREFERENCE.DONOTROUND),
        (4f, DWM_WINDOW_CORNER_PREFERENCE.ROUNDSMALL),
        (8f, DWM_WINDOW_CORNER_PREFERENCE.ROUND),
    ];

    [LibraryImport("dwmapi")]
    [SupportedOSPlatform("windows")]
    private static partial int DwmSetWindowAttribute(nint hwnd, DWMWINDOWATTRIBUTE dwAttribute, in int pvAttribute, uint cbAttribute);

    [SupportedOSPlatform("windows")]
    private static bool Backdropped(FloatingForm form, Seq<BackdropShape> shapes) {
        float most = shapes.Map(static shape => shape.Corners.Largest).Max(0f);
        bool glassy = shapes.Exists(static shape => shape.Backdrop switch { Backdrop.Solid => false, Backdrop.Blur or Backdrop.Glass => true });
        ignore(OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000)
            && DwmSetWindowAttribute(form.NativeHandle, DWMWINDOWATTRIBUTE.WINDOW_CORNER_PREFERENCE,
                (int)s_corners.MinBy(row => float.Abs(row.Radius - most)).Corner, sizeof(int)) >= 0);
        return OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22621)
            && Optional(form.ControlObject as System.Windows.Window).Exists(window => {
                System.Windows.Shell.WindowChrome chrome = Optional(System.Windows.Shell.WindowChrome.GetWindowChrome(window))
                    .IfNone(static () => new System.Windows.Shell.WindowChrome { CaptionHeight = 0d, ResizeBorderThickness = new System.Windows.Thickness(0d) });
                chrome.GlassFrameThickness = glassy ? System.Windows.Shell.WindowChrome.GlassFrameCompleteThickness : new System.Windows.Thickness(0d);
                System.Windows.Shell.WindowChrome.SetWindowChrome(window, chrome);
                if (glassy) window.SetCurrentValue(System.Windows.Controls.Control.BackgroundProperty, System.Windows.Media.Brushes.Transparent);
                else window.InvalidateProperty(System.Windows.Controls.Control.BackgroundProperty);
                return DwmSetWindowAttribute(form.NativeHandle, DWMWINDOWATTRIBUTE.SYSTEMBACKDROP_TYPE,
                    (int)(glassy ? DWM_SYSTEMBACKDROP_TYPE.TRANSIENTWINDOW : DWM_SYSTEMBACKDROP_TYPE.NONE), sizeof(int)) >= 0;
            })
            && glassy;
    }

    // --- [CONTROLS]

    private PlacedControls<Placed> Placing(Key pane)
        => new(
            (key, at, node) => Native(key, node).Bind(control => IO.lift(() => Found(pane).Map(held => {
                (_, PixelLayout layout, SKPoint local) = Seated(held);
                PixelLayout inner = new();
                Placed placed = new(new Panel { Content = inner }, inner, control);
                inner.Add(control, 0, 0);
                layout.Add(placed.Clip, 0, 0);
                return Slotted(placed, layout, at, local);
            }))),
            (placed, at) => IO.lift(() => Found(pane).Map(held => {
                (_, PixelLayout layout, SKPoint local) = Seated(held);
                return Slotted(placed, layout, at, local);
            })),
            static placed => IO.lift(() => {
                placed.Clip.Detach();
                placed.Clip.Dispose();
            }));

    private static Placed Slotted(Placed placed, PixelLayout layout, (SKRect Frame, SKRect Clip) at, SKPoint local) {
        SKRectI clip = SKRectI.Ceiling(SKRect.Create(at.Clip.Left + local.X, at.Clip.Top + local.Y, at.Clip.Width, at.Clip.Height), outwards: true);
        SKRectI control = SKRectI.Round(SKRect.Create(at.Frame.Left + local.X - clip.Left, at.Frame.Top + local.Y - clip.Top, at.Frame.Width, at.Frame.Height));
        layout.Move(placed.Clip, clip.Left, clip.Top);
        placed.Inner.Move(placed.Control, control.Left, control.Top);
        placed.Clip.Size = new Size(clip.Width, clip.Height);
        placed.Control.Size = new Size(control.Width, control.Height);
        return placed;
    }

    // --- [DRAWING]

    private static Fin<Unit> Rastered(Bitmap target, SKImageInfo format, SKRectI stale, float scale, Action<SKCanvas> paint) {
        using BitmapData data = target.Lock();
        using SKSurface? surface = SKSurface.Create(format.WithSize(target.Width, target.Height), data.Data, data.ScanWidth);
        return Optional(surface).ToFin(Fault.Of(UIReason.Refused, target.Size)).Bind(held => {
            held.Canvas.SetMatrix(data.Flipped ? SKMatrix.CreateScaleTranslation(1f, -1f, 0f, target.Height) : SKMatrix.Identity);
            held.Canvas.ClipRect(stale);
            held.Canvas.Scale(scale);
            return IO.lift(() => paint(held.Canvas)).RunSafe();
        });
    }

    private static void Grounded(Graphics graphics, Seq<(Pane Pane, SKPoint Local)> panes)
        => panes.Filter(static held => !held.Pane.Live).Iter(held => held.Pane.Backdrops.Iter(shape => {
            Rgb tint = shape.Tint.ConvertToConfiguration(Configuration.Default).Rgb;
            using IGraphicsPath outline = GraphicsPath.GetRoundRect(
                new RectangleF(shape.Frame.Left + held.Local.X, shape.Frame.Top + held.Local.Y, shape.Frame.Width, shape.Frame.Height),
                shape.Corners.TopLeft, shape.Corners.TopRight, shape.Corners.BottomRight, shape.Corners.BottomLeft);
            graphics.FillPath(new Color((float)tint.R, (float)tint.G, (float)tint.B), outline);
        }));

    private void Painted(SKCanvas canvas, Seq<(Pane Pane, SKPoint Local)> panes, RectangleF clip) {
        canvas.Clear(SKColors.Transparent);
        panes.Iter(held => held.Pane.Painting.Iter(painting => {
            using SKAutoCanvasRestore restored = new(canvas);
            canvas.Translate(held.Local);
            canvas.ClipRect(SKRect.Create(held.Pane.Clip.Left - held.Pane.Frame.Left, held.Pane.Clip.Top - held.Pane.Frame.Top, held.Pane.Clip.Width, held.Pane.Clip.Height));
            using SKPaint? faded = held.Pane.Opacity < 1f ? new() { ColorF = new SKColorF(1f, 1f, 1f, float.Clamp(held.Pane.Opacity, 0f, 1f)) } : null;
            if (faded is not null) canvas.SaveLayer(faded);
            _painter.Draw(canvas, painting, [SKRect.Create(clip.X - held.Local.X, clip.Y - held.Local.Y, clip.Width, clip.Height)]).Run();
        }));
    }

    // --- [TRANSFER]

    private Unit Written(IDataObject target, string id, Transfer transfer) {
        target.SetString(id, _kind);
        return transfer switch {
            Transfer.Text text => ignore(target.Text = text.Value),
            Transfer.Files files => ignore(target.Uris = [.. files.Entries.Map(static entry => new Uri(entry.FullName))]),
            Transfer.Color color => ignore(target.Text = color.Value.Hex),
            Transfer.Keys => unit,
        };
    }

    private Option<Transfer> Read(IDataObject source) {
        Option<Transfer> local = source.Contains(_kind) switch {
            true => Optional(source.GetString(_kind)).Bind(id => _dragged.Filter(held => string.Equals(held.Id, id, StringComparison.Ordinal)).Map(static held => held.Value)
                || _copied.Filter(held => string.Equals(held.Id, id, StringComparison.Ordinal)).Map(static held => held.Value)),
            false => None,
        };
        return local
            || Some(source).Filter(static held => held.ContainsUris)
                .Map(static held => toSeq(held.Uris).Filter(static uri => uri.IsFile)
                    .Map(static FileSystemInfo (uri) => Directory.Exists(uri.LocalPath) ? new DirectoryInfo(uri.LocalPath) : new FileInfo(uri.LocalPath)).Strict())
                .Filter(static files => !files.IsEmpty).Map(static Transfer (files) => new Transfer.Files(files))
            || Some(source).Filter(static held => held.ContainsText).Map(static Transfer (held) => new Transfer.Text(held.Text));
    }

    private Fin<Unit> Lifted(Pane pane, PaneChange.Lifted lifted) {
        Drawable surface = Seated(pane).Surface;
        return lifted.Preview.Traverse(preview => {
            Size size = Size.Ceiling(new SizeF(preview.Bounds.Width, preview.Bounds.Height));
            Bitmap made = new(Size.Max(new Size(1, 1), size), PixelFormat.Format32bppRgba);
            return Rastered(made, _format, SKRectI.Create(made.Width, made.Height), 1f, canvas => {
                canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
                _painter.Draw(canvas, preview, []).Run();
            }).MapFail(error => fun(made.Dispose)().Return(error)).Map(_ => made);
        }).As().Map(image => {
            Ended();
            string id = Guid.NewGuid().ToString();
            _dragged = (id, lifted.Transfer, image);
            Application.Instance.AsyncInvoke(() => _dragged.Filter(held => string.Equals(held.Id, id, StringComparison.Ordinal)).Iter(held => {
                using DataObject data = new();
                Written(data, id, held.Value);
                held.Preview.Match(
                    Some: bitmap => surface.DoDragDrop(data, DragEffects.All, bitmap, lifted.Preview.Map(preview =>
                        new PointF(lifted.At.X - preview.Bounds.Left, lifted.At.Y - preview.Bounds.Top)).IfNone(PointF.Empty)),
                    None: () => surface.DoDragDrop(data, DragEffects.All));
            }));
            return unit;
        });
    }

    private void Ended() {
        _dragged.Bind(static held => held.Preview).Iter(static held => held.Dispose());
        _dragged = None;
    }

    private Option<string> Filed(FileDialog dialog, PaneChange.Browsing asked) {
        using FileDialog shown = dialog;
        asked.Rules.Kinds.Iter(kind => shown.Filters.Add(new FileFilter(kind.Name, [.. kind.Extensions.Map(static extension => $".{extension}")])));
        asked.Current.Iter(current => shown.FileName = current);
        return shown.ShowDialog(Docked) switch {
            DialogResult.Ok => Some(shown.FileName),
            _ => None,
        };
    }

    private Option<string> Foldered(PaneChange.Browsing asked) {
        using SelectFolderDialog shown = new();
        asked.Current.Iter(current => shown.Directory = current);
        return shown.ShowDialog(Docked) switch {
            DialogResult.Ok => Some(shown.Directory),
            _ => None,
        };
    }

    // --- [INPUT]

    internal static SKPoint At(PointF location, SKPoint origin) => new(location.X + origin.X, location.Y + origin.Y);

    public static KeyModifiers Modifiers(Keys keys) {
        Application application = Application.Instance;
        Keys primary = application.CommonModifier;
        Keys alternate = application.AlternateModifier;
        return Seq(
                (Mask: primary, Flag: KeyModifiers.Primary),
                (Mask: alternate, Flag: KeyModifiers.Option),
                (Mask: Keys.Shift, Flag: KeyModifiers.Shift),
                (Mask: Keys.Control & ~(primary | alternate), Flag: KeyModifiers.Control))
            .Filter(row => (keys & row.Mask) is not Keys.None)
            .Fold(KeyModifiers.None, static (held, row) => held | row.Flag);
    }

    public static Option<(KeyName Key, KeyModifiers Modifiers)> Keyed(KeyEventArgs args)
        => (args.Key switch {
            >= Keys.A and <= Keys.Z => Some<KeyName>((char)('a' + (args.Key - Keys.A))),
            >= Keys.D0 and <= Keys.D9 => Some<KeyName>((char)('0' + (args.Key - Keys.D0))),
            >= Keys.Keypad0 and <= Keys.Keypad9 => Some<KeyName>((char)('0' + (args.Key - Keys.Keypad0))),
            >= Keys.F1 and <= Keys.F12 => Some<KeyName>(ConsoleKey.F1 + (args.Key - Keys.F1)),
            >= Keys.F13 and <= Keys.F24 => Some<KeyName>(ConsoleKey.F13 + (args.Key - Keys.F13)),
            Keys.Tab => Some<KeyName>(ConsoleKey.Tab),
            Keys.Enter => Some<KeyName>(ConsoleKey.Enter),
            Keys.Escape => Some<KeyName>(ConsoleKey.Escape),
            Keys.Space => Some<KeyName>(ConsoleKey.Spacebar),
            Keys.Backspace => Some<KeyName>(ConsoleKey.Backspace),
            Keys.Delete => Some<KeyName>(ConsoleKey.Delete),
            Keys.Insert => Some<KeyName>(ConsoleKey.Insert),
            Keys.Home => Some<KeyName>(ConsoleKey.Home),
            Keys.End => Some<KeyName>(ConsoleKey.End),
            Keys.PageUp => Some<KeyName>(ConsoleKey.PageUp),
            Keys.PageDown => Some<KeyName>(ConsoleKey.PageDown),
            Keys.Left => Some<KeyName>(ConsoleKey.LeftArrow),
            Keys.Right => Some<KeyName>(ConsoleKey.RightArrow),
            Keys.Up => Some<KeyName>(ConsoleKey.UpArrow),
            Keys.Down => Some<KeyName>(ConsoleKey.DownArrow),
            Keys.Minus or Keys.Subtract => Some<KeyName>('-'),
            Keys.Add => Some<KeyName>('+'),
            Keys.Multiply => Some<KeyName>('*'),
            Keys.Equal => Some<KeyName>('='),
            Keys.Comma => Some<KeyName>(','),
            Keys.Period or Keys.Decimal => Some<KeyName>('.'),
            Keys.Semicolon => Some<KeyName>(';'),
            Keys.Slash or Keys.Divide => Some<KeyName>('/'),
            Keys.Grave => Some<KeyName>('`'),
            Keys.LeftBracket => Some<KeyName>('['),
            Keys.Backslash => Some<KeyName>('\\'),
            Keys.RightBracket => Some<KeyName>(']'),
            Keys.Quote => Some<KeyName>('\''),
            _ => None,
        }).Map(key => (key, Modifiers(args.Modifiers)));

    public static bool IsDirectionInvertedFromDevice
        => OperatingSystem.IsMacOS() && AppKit.NSApplication.SharedApplication.CurrentEvent is { Type: AppKit.NSEventType.ScrollWheel, IsDirectionInvertedFromDevice: true };

    public static Option<PointerButton> Button(MouseButtons buttons) => s_buttons.Find(row => buttons.HasFlag(row.Held)).Map(static row => row.Button);

    internal static Cursor Pointer(CursorShape shape)
        => Cursors.Cached(shape.Map(
            @default: CursorType.Default, pointer: CursorType.Pointer, text: CursorType.IBeam, crosshair: CursorType.Crosshair, move: CursorType.SizeAll,
            grab: CursorType.Move, grabbing: CursorType.Move, columnResize: CursorType.VerticalSplit, rowResize: CursorType.HorizontalSplit, notAllowed: CursorType.NotAllowed));

    private Option<Key> Keyboard(Option<Key> window) => window || _session.Map(static session => session.Pane) || _focused || _hovered;

    private bool Keyed(Option<Key> window, KeyEventArgs args) {
        Option<(Key Pane, KeyName Name)> prior = _down.Find(args.Key);
        return Keyed(args).Exists(keyed => (prior.Map(static held => held.Pane) || Keyboard(window)).Exists(pane => {
            bool taken = Sent(new HostSignal.Received(pane, new InputEvent.Pressed(keyed.Key) { Modifiers = keyed.Modifiers, Repeated = prior.IsSome }));
            _down = taken && _panes.ContainsKey(pane) ? _down.AddOrUpdate(args.Key, (pane, keyed.Key)) : _down;
            return taken;
        }));
    }

    private bool Released(Option<Key> window, KeyEventArgs args) {
        Option<(Key Pane, KeyName Name)> chord = _down.Find(args.Key) || (from pane in Keyboard(window) from keyed in Keyed(args) select (Pane: pane, Name: keyed.Key));
        _down = _down.Remove(args.Key);
        return chord.Exists(held => Sent(new HostSignal.Received(held.Pane, new InputEvent.Released(held.Name) { Modifiers = Modifiers(args.Modifiers) })));
    }

    private void Released(Drawable surface) {
        _pressed = None;
        if (surface.IsMouseCaptured) surface.ReleaseMouseCapture();
    }

    private void Cancelled(Drawable surface)
        => (from key in _pressed
            from pane in _panes.Find(key)
            let seat = Seated(pane)
            where ReferenceEquals(seat.Surface, surface)
            select (Key: key, At: _pointed.Map(held => At(held.At, SKPoint.Empty - seat.Local)).IfNone(SKPoint.Empty)))
            .Iter(press => {
                Released(surface);
                ignore(Sent(new HostSignal.Received(press.Key, new InputEvent.Pointer(EditPhase.Cancel, press.At, PointerButton.Primary, 0))));
            });

    private Option<(Key Pane, SKPoint At)> Aimed(Option<Key> window, PointF location, Touches takes)
        => window.Map(key => (Pane: key, At: At(location, SKPoint.Empty)))
           || _pressed.Bind(key => _panes.Find(key).Map(pane => (Pane: key, At: At(location, SKPoint.Empty - Seated(pane).Local))))
           || toSeq(_panes.Filter(static pane => pane.Window.IsNone).AsIterable().OrderByDescending(static held => held.Value.Order))
               .Map(held => (held.Key, At: At(location, SKPoint.Empty - Seated(held.Value).Local), held.Value.Touches))
               .Find(aim => aim.Touches.Exists(shape => shape.Takes.HasFlag(takes) && shape.Holds(aim.At)))
               .Map(static aim => (Pane: aim.Key, aim.At));

    private Option<Key> Pointed(Option<Key> window, EditPhase phase, int clicks, MouseEventArgs args)
        => Button(args.Buttons).Match(
            Some: button => Aimed(window, args.Location, button.Takes)
                .Filter(aim => Sent(new HostSignal.Received(aim.Pane, new InputEvent.Pointer(phase, aim.At, button, clicks) {
                    Stylus = new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, Eraser: false),
                    Modifiers = Modifiers(args.Modifiers),
                })))
                .Map(static aim => aim.Pane),
            None: () => Hovered(Aimed(window, args.Location, Touches.None), Modifiers(args.Modifiers)));

    private Option<Key> Hovered(Option<(Key Pane, SKPoint At)> aim, KeyModifiers modifiers) {
        Option<Key> left = _hovered.Filter(prior => aim.ForAll(held => held.Pane != prior));
        _hovered = aim.Map(static held => held.Pane);
        left.Iter(prior => ignore(Sent(new HostSignal.Received(prior, new InputEvent.Hover(None) { Modifiers = modifiers }))));
        return aim.Filter(held => Sent(new HostSignal.Received(held.Pane, new InputEvent.Hover(held.At) { Modifiers = modifiers }))).Map(static held => held.Pane);
    }

    private DragEffects Dropped(Option<Key> window, EditPhase phase, DragEventArgs args)
        => (from transfer in Read(args.Data)
            from aim in Aimed(window, args.Location, Touches.Press)
            where Sent(new HostSignal.Received(aim.Pane, new InputEvent.Drop(phase, aim.At, transfer) { Modifiers = Modifiers(args.Modifiers) }))
            select args.AllowedEffects).IfNone(DragEffects.None);

    private Drawable Wired(Drawable surface, Option<Key> window, Backing backing) {
        MagnificationGesture magnified = new();
        RotationGesture rotated = new();
        surface.AllowDrop = true;
        surface.Gestures.Add(magnified);
        surface.Gestures.Add(rotated);
        surface.Paint += (_, args) => {
            Seq<(Pane Pane, SKPoint Local)> panes = Surfaced(window).Strict();
            Grounded(args.Graphics, panes);
            Optional(surface.ParentWindow).Iter(parent => backing.Drawn(args.Graphics, canvas => Painted(canvas, panes, args.ClipRectangle),
                args.ClipRectangle, surface.Size, parent.LogicalPixelSize).ThrowIfFail());
            if (_frames && window.IsNone && !EtoAppearance.Wpf(surface)) Application.Instance.AsyncInvoke(() => {
                Ticked();
                Kicked();
            });
        };
        surface.SizeChanged += (_, _) => Staged();
        surface.GotFocus += (_, _) => Staged();
        surface.LostFocus += (_, _) => {
            HashMap<Keys, (Key Pane, KeyName Name)> down = _down;
            _down = [];
            down.Iter((_, held) => ignore(Sent(new HostSignal.Received(held.Pane, new InputEvent.Released(held.Name)))));
            Cancelled(surface);
            Keyboard(window).Iter(pane => ignore(Sent(new HostSignal.Received(pane, new InputEvent.Unfocused()))));
            Staged();
        };
        void Pressed(MouseEventArgs args, int clicks) {
            _pointed = (window, args.Location);
            Option<Key> taken = Pointed(window, EditPhase.Begin, clicks, args);
            args.Handled = taken.IsSome;
            taken.Filter(pane => args.Buttons.HasFlag(MouseButtons.Primary) && _panes.ContainsKey(pane)).Iter(pane => {
                _pressed = pane;
                if (!surface.CaptureMouse()) Cancelled(surface);
            });
        }

        surface.MouseDown += (_, args) => Pressed(args, 1);
        surface.MouseDoubleClick += (_, args) => Pressed(args, 2);
        surface.MouseMove += (_, args) => {
            _pointed = (window, args.Location);
            args.Handled = Pointed(window, EditPhase.Step, 0, args).IsSome;
        };
        surface.MouseUp += (_, args) => {
            args.Handled = Pointed(window, EditPhase.Commit, 0, args).IsSome;
            if (args.Buttons.HasFlag(MouseButtons.Primary)) Released(surface);
        };
        surface.MouseLeave += (_, args) => args.Handled = Hovered(None, Modifiers(args.Modifiers)).IsSome;
        surface.MouseWheel += (_, args) => args.Handled = Aimed(window, args.Location, Touches.Scroll).Exists(aim => Sent(new HostSignal.Received(aim.Pane,
            new InputEvent.Scroll(EditPhase.Step, aim.At, new Vector2(-args.Delta.Width, -args.Delta.Height)
                * _line) { Modifiers = Modifiers(args.Modifiers), IsDirectionInvertedFromDevice = args.IsDirectionInverted })));
        magnified.Activated += (_, _) => _pointed.Filter(held => held.Window == window).Bind(held => Aimed(window, held.At, Touches.Magnify))
            .Iter(aim => ignore(Sent(new HostSignal.Received(aim.Pane, new InputEvent.Magnify(EditPhase.Step, aim.At, magnified.Magnification)))));
        rotated.Activated += (_, _) => _pointed.Filter(held => held.Window == window).Bind(held => Aimed(window, held.At, Touches.Magnify))
            .Iter(aim => ignore(Sent(new HostSignal.Received(aim.Pane, new InputEvent.Rotate(EditPhase.Step, aim.At, float.DegreesToRadians(rotated.Rotation))))));
        surface.KeyDown += (_, args) => args.Handled = Keyed(window, args);
        surface.KeyUp += (_, args) => args.Handled = Released(window, args);
        surface.TextInput += (_, args) => args.Cancel = Keyboard(window).Exists(pane => Sent(new HostSignal.Received(pane, new InputEvent.Inserted(args.Text))));
        surface.TextComposition += (_, args) => args.Handled = Keyboard(window)
            .Exists(pane => Sent(new HostSignal.Received(pane, new InputEvent.Composed(args.Text, args.Text.Length))));
        surface.TextInsertionBoundsRequested += (_, args) => args.Bounds = (
            from session in _session
            from pane in _panes.Find(session.Pane)
            let range = session.Selection.Marked.IfNone(session.Selection.Range)
            let at = session.Bounds(range.Start, range.End)
            let local = Seated(pane).Local
            select new RectangleF(at.Left + local.X, at.Top + local.Y, at.Width, at.Height)).ToNullable();
        surface.DragEnd += (_, _) => {
            Released(surface);
            Ended();
        };
        surface.DragEnter += (_, args) => args.Effects = Dropped(window, EditPhase.Begin, args);
        surface.DragOver += (_, args) => args.Effects = Dropped(window, EditPhase.Step, args);
        surface.DragLeave += (_, args) => args.Effects = Dropped(window, EditPhase.Cancel, args);
        surface.DragDrop += (_, args) => args.Effects = Dropped(window, EditPhase.Commit, args);
        return surface;
    }

    // --- [RELEASE]

    public void Dispose()
        => ignore(when(!_disposed, IO.lift(() => {
            _disposed = true;
            _answer = static _ => IO.pure(value: false);
        }).Bind(_ => Run(frames: false))
            .Bind(_ => toSeq(_panes.Values).Traverse(static pane => pane.Controls.Released).As().Map(static _ => unit))
            .Ensuring(IO.lift(() => {
                _panes.Iter(static (_, pane) => pane.Provider.Iter(static provider => provider.Released()));
                Floated.Iter(static held => held.Window.Dispose());
                _panes = [];
                _down = [];
                _copied = None;
                Ended();
                _scope.Dispose();
                _backing.Dispose();
                _painter.Dispose();
                Shaping.Dispose();
                _layout.Dispose();
                Docked.Dispose();
            }))).As().RunSafe());
}
