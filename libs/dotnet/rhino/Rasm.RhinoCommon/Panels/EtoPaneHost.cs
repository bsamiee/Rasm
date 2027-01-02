using System.Numerics;
using System.Runtime.Versioning;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.AppKit;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.RhinoCommon.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EtoPaneHost : OverlayHost {
    private sealed record NativeSlot(Panel Clip, PixelLayout Inner, Control Control);

    private sealed record Seat(Option<Key> Pane, Drawable Surface, PixelLayout Layout, RasterSurface Backing, Option<FloatingForm> Form, EtoTextInput Text) {
        internal IO<Unit> Released
            => (Seq(IO.lift(Text.Dispose))
                + Form.ToSeq().Bind(static form => Seq(IO.lift(form.Close), IO.lift(() => ignore(form.Content = null))))
                + Seq(IO.lift(() => ignore(Surface.Content = null)), IO.lift(Layout.Dispose), IO.lift(Surface.Dispose))
                + Form.ToSeq().Map(static form => IO.lift(form.Dispose))
                + Seq(IO.lift(Backing.Dispose))).RunEvery();
    }

    private sealed class PaneView(EtoPaneHost host, Seat seat, PresentedPane initial) : IPaneView {
        private Option<ResourceLease> _lease;

        internal Seat Seat { get; } = seat;
        public PresentedPane Pane { get; private set; } = initial;
        public float Scale => Seat.Surface.ParentWindow?.LogicalPixelSize ?? host.Scale;
        private PlacedControls<NativeSlot> Slots => field ??= new((key, at, node) => host.Native(key, node).Bind(control =>
            IO.lift(() => new NativeSlot(new Panel(), new PixelLayout(), control)).Transferring(slot => IO.lift(() => {
                slot.Clip.Content = slot.Inner;
                slot.Inner.Add(slot.Control, 0, 0);
                Seat.Layout.Add(slot.Clip, 0, 0);
                _ = Slotted(slot, at);
                return slot;
            }), Detached)), (slot, at) => IO.lift(() => Slotted(slot, at)), Detached);

        public Option<PaneRenderer> Renderer => host._renderer;
        internal SKPoint Local => Seat.Form.IsSome ? SKPoint.Empty : Pane.Frame.Location + host._placed.Shift;
        internal bool HoldsKeyboard => Slots.Controls.Values.Any(static slot => slot.Control.HasFocus || (EtoAppearance.Wpf(slot.Clip) && KeyboardWithin(slot.Clip)));

        // --- [PRESENTING]

        public void Show(PresentedPane pane) {
            PresentedPane prior = Pane;
            Option<ResourceLease> painted = _lease.Filter(_ => !ReferenceEquals(prior.Painting, pane.Painting));
            bool restyled = _lease.IsNone || prior.Backdrops != pane.Backdrops || prior.Frame.Size != pane.Frame.Size;
            bool moved = restyled || prior.Region != pane.Region || prior.Frame != pane.Frame || prior.Clip != pane.Clip || prior.Opacity != pane.Opacity;
            if (moved) Invalidate();
            Pane = pane;
            if (_lease.IsNone || painted.IsSome) _lease = pane.Painting.Retain();
            painted.Iter(static lease => lease.Dispose());
            if (moved) {
                host.Frame(this);
                Invalidate();
            } else if (painted.IsSome) {
                Redraw(pane.Damage.Filter(damage => ReferenceEquals(damage.Since, prior.Painting)).Map(static damage => damage.Area).IfNone([pane.Painting.Bounds]));
            }
        }

        public void Invalidate() => Redraw([SKRect.Create(Pane.Frame.Size)]);
        public void Underlaid() => Invalidate();

        internal Fin<ResourceLease> Draw(SKCanvas canvas) {
            using SKAutoCanvasRestore restored = new(canvas);
            bool floated = Seat.Form.IsSome;
            canvas.Translate(Local);
            canvas.ClipRect(floated ? SKRect.Create(Pane.Frame.Size) : Pane.LocalClip);
            PaneBackdrop backdrop = new() { Behind = host.Behind(Pane) };
            return host._renderer.Render(canvas, Pane.Painting, backdrop, opacity: floated ? 1f : Pane.Opacity).RunSafe();
        }

        private void Redraw(Seq<SKRect> areas) {
            SKPoint local = Local;
            areas.Iter(area => Seat.Surface.Invalidate(Rectangle.Ceiling(new RectangleF(area.Left + local.X, area.Top + local.Y, area.Width, area.Height)), invalidateChildren: false));
        }

        // --- [CONTROLS]

        public IO<Unit> Fill(Seq<AccessibilityNotice> notices)
            => Slots.Show(Pane, Local) >> IO.lift(() => {
                if (EtoAppearance.Wpf(Seat.Surface)) {
                    int level = host.Shown.Panes.AsSpan().IndexOf(Pane);
                    foreach (NativeSlot slot in Slots.Controls.Values) Layer(slot.Clip, float.Min(Pane.Opacity, 1f), level);
                }

                foreach (AccessibilityNotice.Announced notice in notices.OfType<AccessibilityNotice.Announced>())
                    Announce(Seat.Surface, notice.Element, notice.Text, notice.Live);
            });

        private Unit Slotted(NativeSlot slot, (SKRect Frame, SKRect Clip) at) {
            SKRectI clip = SKRectI.Ceiling(at.Clip, outwards: true);
            SKRectI control = SKRectI.Round(SKRect.Create(at.Frame.Location - new SKPoint(clip.Left, clip.Top), at.Frame.Size));
            slot.Clip.Visible = !clip.IsEmpty;
            Seat.Layout.Move(slot.Clip, clip.Left, clip.Top);
            slot.Inner.Move(slot.Control, control.Left, control.Top);
            slot.Clip.Size = new Size(clip.Width, clip.Height);
            slot.Control.Size = new Size(control.Width, control.Height);
            return unit;
        }

        private IO<Unit> Detached(NativeSlot slot)
            => Seq(IO.lift(slot.Control.Detach), IO.lift(slot.Clip.Detach), IO.lift(() => ignore(slot.Clip.Content = null)), IO.lift(slot.Inner.Dispose), IO.lift(slot.Clip.Dispose)).RunEvery()
                .Catch(error => IO.lift(() => host.Observed(error, nameof(Detached)))).As();

        [SupportedOSPlatform("windows")]
        private static void Layer(Panel clip, float opacity, int level) {
            if (clip.ControlObject is not System.Windows.UIElement native) return;
            (native.ClipToBounds, native.Opacity) = (true, opacity);
            System.Windows.Controls.Panel.SetZIndex(native, level);
        }

        [SupportedOSPlatform("windows")]
        private static bool KeyboardWithin(Control control) => control.ControlObject is System.Windows.UIElement { IsKeyboardFocusWithin: true };

        // --- [CLEANUP]

        public IO<Unit> Closed
            => Seq(
                Slots.Released,
                IO.lift(() => _lease.Iter(static lease => lease.Dispose())),
                Seat.Form.Match(
                    Some: form => Seq(IO.lift(() => host.Forget(Seat)), IO.lift(() => form.HasFocus && host.Shown.KeyboardOwner.IsNone ? host.Return(Pane.Region) : unit), Seat.Released).RunEvery(),
                    None: () => IO.lift(Invalidate))).RunEvery();
    }

    internal static HostThread Main { get; } = new(static () => Application.Instance is not { IsUIThread: false }, static work => {
        if (Application.Instance is { } app) app.AsyncInvoke(work);
        else work();
    });

    private readonly TimeProvider _clock;
    private readonly SKSurfaceProperties _properties;
    private readonly PaneRenderer _renderer;
    private readonly Seat _docked;
    private readonly IDisposable _appearing;

    private CoveredWindows? _covered;
    private Option<Window> _window;
    private Option<(Seat Seat, DataTransfer Transfer)> _dropping;
    private Option<(Seat Seat, PointF At)> _pointed;
    private Option<(Seat Seat, PointerButton Button)> _pressed;
    private (SKPoint Corner, SKPoint Shift) _placed;
    private bool _carried;
    private bool _rendering;
    private bool _awaitingTick;

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.lift<Control>(static () => new Panel());

    public EtoPaneHost(TimeProvider clock) : base(Main) {
        _clock = clock;
        using Bitmap probe = new(1, 1, PixelFormat.Format32bppRgba);
        using BitmapData data = probe.Lock();
        (_properties, _renderer, _docked, _appearing) = (
            from properties in use(static () => new SKSurfaceProperties(SKPixelGeometry.Unknown))
            from renderer in use(() => new PaneRenderer(new PaintDevice.Raster(), RasterSurface.Format(data), properties))
            from seat in use(Seated(None), static held => held.Released)
            from appearing in use(EtoAppearance.Watch(seat.Surface, IO.lift(() => {
                Views.Iter(static held => held.Invalidate());
                _ = Restyled();
            })))
            select (properties, renderer, seat, appearing)).BracketFail().Run();
        Docked.LoadComplete += (_, _) => Attached(Optional(Docked.ParentWindow));
        Docked.UnLoad += (_, _) => Attached(None);
        Docked.Shown += (_, _) => Attached(_window);
        Application.Instance.IsActiveChanged += Moved;
        Keyboard.ModifiersChanged += ModifiersChanged;
    }

    public Drawable Docked => _docked.Surface;
    private Seq<PaneView> Views => toSeq(Panes.Values).Map(static held => (PaneView)held);
    private Seq<Seat> Seats => Views.Map(static held => held.Seat).Filter(static seat => seat.Form.IsSome).Add(_docked);
    private bool FloatHasFocus => Seats.Exists(static seat => seat.Form.Exists(static form => form.HasFocus));

    private Option<PaneView> Viewed(Key pane) => Panes.Find(pane).Map(static held => (PaneView)held);

    // --- [STAGE]

    public override IO<HostAppearance> Appearance => EtoAppearance.Read(Docked, Fonts);

    protected override Fin<Unit> Covered(Seq<CoveredView> views) {
        if (!views.IsEmpty && !EtoAppearance.Wpf(Docked)) return Fault.Of(SkiaReason.Refused, Docked.Platform.ID);
        Uncover();
        _covered = views.IsEmpty || !OperatingSystem.IsWindows() ? null : new CoveredWindows(views, () => ignore(Restaged()));
        Views.Iter(Frame);
        return Restaged();
    }

    private void Uncover() {
        if (OperatingSystem.IsWindows()) _covered?.Dispose();
    }

    private Seq<(CoveredView Covered, nint Root, SKRect Frame)> Regions => OperatingSystem.IsWindows() && _covered is { } held ? held.Regions : [];

    private Option<nint> Rooted(Option<Key> region) {
        Seq<(CoveredView Covered, nint Root, SKRect Frame)> regions = Regions;
        return region.Bind(key => regions.Find(held => held.Covered.Key == key)).Map(static held => held.Root) || regions.Head.Map(static held => held.Root);
    }

    private static SKRect Bounds(Seq<(CoveredView Covered, nint Root, SKRect Frame)> regions, Option<nint> root)
        => regions.Filter(held => root == Some(held.Root)).Map(static held => held.Frame) is { IsEmpty: false } frames ? frames.Tail.Fold(frames[0], SKRect.Union) : SKRect.Empty;

    private SKPoint Screened => Docked.Loaded && Docked.PointToScreen(PointF.Empty) is var at ? new SKPoint(at.X, at.Y) : SKPoint.Empty;
    private SKPoint Corner => Regions is { IsEmpty: false } regions ? Bounds(regions, Rooted(None)).Location : Screened;

    private static SKPoint Cornered((CoveredView Covered, nint Root, SKRect Frame) region)
        => region.Frame.Location - region.Covered.Part.Map(static part => part.Location).IfNone(SKPoint.Empty);

    protected override Option<SKPoint> Origin(Key region) => Regions.Find(held => held.Covered.Key == region).Map(held => Cornered(held) - Corner);

    private float Scale
        => (_window.Map(static window => window.LogicalPixelSize) || (OperatingSystem.IsWindows() ? Rooted(None).Map(CoveredWindows.Scale) : None))
            .IfNone(static () => Screen.PrimaryScreen.LogicalPixelSize);

    protected override Stage Measured() {
        SKRect docked = SKRect.Create(Screened, new SKSize(Docked.Width, Docked.Height));
        Seq<(CoveredView Covered, nint Root, SKRect Frame)> regions = Regions;
        Option<nint> root = regions.Head.Map(static held => held.Root);
        SKRect bounds = regions.IsEmpty ? docked : Bounds(regions, root);
        bool visible = Docked.Loaded && Docked.Visible;
        return new Stage(SKRect.Create(bounds.Size), Scale) {
            Panel = Some(docked).Filter(frame => visible && !frame.IsEmpty)
                .Bind(frame => regions.IsEmpty ? Some((UnitPoint.Center, SKRect.Create(frame.Size))) : Skia.Layout.Stage.Edged(bounds, frame)),
            PanelFloats = OperatingSystem.IsWindows() && root.Exists(Apart),
            Regions = regions.Map(held => new StageRegion(held.Covered.Key, Local(held.Frame)) {
                Occupied = held.Covered.Occupied.Map(area => Within(held, area)).Strict(),
                Subjects = held.Covered.Subjects.Map(area => Within(held, area)).Strict(),
                Beneath = Tones(held.Covered.Key),
                Window = Some(held.Root).Filter(own => root != Some(own)).Map(own => Local(Bounds(regions, own))),
            }).Strict(),
            Window = Docked.Parent is Window,
            Phase = (!regions.IsEmpty || visible, Application.Instance.IsActive && (FloatHasFocus || _window.Exists(static window => window.HasFocus)
                || regions.Exists(static held => OperatingSystem.IsWindows() && CoveredWindows.IsForeground(held.Root)))) switch {
                    (false, _) => StagePhase.Hidden,
                    (true, false) => StagePhase.Inactive,
                    (true, true) => StagePhase.Active,
                },
        };

        SKRect Local(SKRect frame) => SKRect.Create(frame.Location - bounds.Location, frame.Size);

        SKRect Within((CoveredView Covered, nint Root, SKRect Frame) held, SKRect area) => Local(SKRect.Create(Cornered(held) + area.Location, area.Size));
    }

    [SupportedOSPlatform("windows")]
    private bool Apart(nint views) => _window.Exists(window => !CoveredWindows.Holds(views, window.NativeHandle));

    protected override Unit Restaged() => Deferred(Replaced);

    private void Replaced() {
        (SKPoint corner, SKPoint shift) = (Corner, Corner - Screened);
        (bool moved, bool shifted) = (_placed.Corner != corner, _placed.Shift != shift);
        _placed = (corner, shift);
        if (moved) Views.Iter(Frame);
        if (shifted) {
            _ = Observed(Views.Filter(static held => held.Seat.Form.IsNone).Map(static held => held.Fill([])).RunEvery().RunSafe());
            Docked.Invalidate(invalidateChildren: false);
        }

        _ = Staged();
    }

    private void Attached(Option<Window> window) {
        if (window.IsNone) Forget(_docked);
        _window.Iter(prior => {
            prior.LogicalPixelSizeChanged -= Moved;
            prior.LocationChanged -= Moved;
        });
        _window = window;
        window.Iter(next => {
            next.LogicalPixelSizeChanged += Moved;
            next.LocationChanged += Moved;
        });
        Paced();
        _ = Restaged();
    }

    private void Moved(object? sender, EventArgs args) {
        if (!Application.Instance.IsActive) _ = Released(KeyModifiers.None);
        _ = Restaged();
    }

    // --- [SEATS]

    protected override IO<IPaneView> Opened(PresentedPane pane)
        => (pane.Plane == PanePlane.Docked ? IO.pure(_docked) : IO.lift(() => Fault.Unless(!Regions.IsEmpty || Docked.ParentWindow is not null, SkiaReason.Refused, pane.Key))
            .Bind(_ => Seated(Some(pane.Key)))
            .Transferring(seat => IO.lift(() => {
                seat.Form.Iter(form => {
                    form.Content = seat.Surface;
                    Frame(form, pane);
                    form.Closed += (_, _) => {
                        if (Viewed(pane.Key).Exists(held => ReferenceEquals(held.Seat, seat))) _ = Sent(pane.Key, new InputEvent.Closed());
                    };
                    form.Show();
                });
                return seat;
            }), static seat => seat.Released)).Map<IPaneView>(seat => new PaneView(this, seat, pane));

    private IO<Seat> Seated(Option<Key> pane)
        => (from layout in use(static () => new PixelLayout())
            from surface in use(() => new Drawable { Content = layout, CanFocus = true, AllowDrop = true, Cursor = Shown.Cursor.Cursor })
            from backing in use(static () => new RasterSurface())
            from text in use(() => new EtoTextInput(surface, () => Shown.Entering.Filter(session => Viewed(session.Pane).Exists(held => ReferenceEquals(held.Seat.Surface, surface))),
                input => (input.Pane.IsSome || Shown.Entering.IsNone) && Sent(input.Pane || pane || Shown.KeyboardOwner, input),
                (key, area) => Viewed(key).Map(static held => held.Local).Map(local => new RectangleF(area.Left + local.X, area.Top + local.Y, area.Width, area.Height))))
            from form in pane.IsSome
                ? use(static () => new FloatingForm { WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = false }).Map(Some)
                : IO.pure(Option<FloatingForm>.None)
            let seat = new Seat(pane, surface, layout, backing, form, text)
            from observed in IO.lift(() => Observe(seat))
            select seat).BracketFail();

    private void Frame(PaneView held) => held.Seat.Form.Iter(form => Frame(form, held.Pane));

    private void Frame(FloatingForm form, PresentedPane pane) {
        if (Rooted(pane.Region).IfNone(0) is not 0 and var root && OperatingSystem.IsWindows()) CoveredWindows.Own(form, root);
        else if (Docked.ParentWindow is { } parent && !ReferenceEquals(form.Owner, parent)) form.Owner = parent;
        SKPoint at = Corner + pane.Frame.Location;
        Rectangle bounds = Rectangle.Round(new RectangleF(at.X, at.Y, pane.Frame.Width, pane.Frame.Height));
        if (form.Bounds != bounds) form.Bounds = bounds;
        if (form.Opacity != pane.Opacity) form.Opacity = pane.Opacity;
    }

    private SKPoint At(Seat seat, PointF location)
        => new SKPoint(location.X, location.Y) + seat.Pane.Bind(Viewed).Map(static held => held.Pane.Frame.Location).IfNone(() => SKPoint.Empty - _placed.Shift);

    protected override void Pointed() => Seats.Iter(seat => seat.Surface.Cursor = Shown.Cursor.Cursor);

    // --- [KEYBOARD_FOCUS]

    protected override void Focused(bool asked) {
        Seats.Iter(static seat => ignore(seat.Text.Follow()));
        if (!asked) return;
        _ = Shown.KeyboardOwner.Bind(Viewed).Filter(static held => held.Pane.Visible).Match(
            Some: held => Take(held, Shown.Entering.IsSome),
            None: () => {
                Option<Option<Key>> left = Views.Find(static held => held.Seat.Form.Exists(static form => form.HasFocus)).Map(static held => held.Pane.Region)
                    || Some(Option<Key>.None).Filter(_ => _carried && _window.Exists(static window => window.HasFocus));
                _carried = false;
                return left.Iter(region => ignore(Return(region)));
            });
    }

    private Unit Take(PaneView held, bool editing) {
        if (held.Seat.Surface.HasFocus || (!editing && held.HoldsKeyboard)) return unit;
        _carried = held.Seat.Form.IsNone && FloatHasFocus;
        if (_carried) _window.Iter(static window => window.Focus());
        held.Seat.Form.Filter(static form => !form.HasFocus).Iter(static form => form.Focus());
        held.Seat.Surface.Focus();
        return unit;
    }

    private Unit Return(Option<Key> region) {
        if (Rooted(region).IfNone(0) is not 0 and var root && OperatingSystem.IsWindows()) CoveredWindows.Activate(root);
        else Docked.ParentWindow?.Focus();
        return unit;
    }

    [SupportedOSPlatform("windows")]
    private void EnteredByTab(Drawable surface) {
        if (!System.Windows.Input.Keyboard.IsKeyDown(System.Windows.Input.Key.Tab) || surface.ControlObject is not System.Windows.UIElement native) return;
        KeyModifiers shift = Keyboard.Modifiers.KeyModifiers & KeyModifiers.Shift;
        Main.Post(() => {
            if (Disposed || Shown.KeyboardOwner.IsSome || !native.IsKeyboardFocused) return;
            bool taken = Shown.Panes.Find(static pane => pane.Plane == PanePlane.Docked && pane.Visible)
                .Exists(pane => Sent(pane.Key, new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shift }));
            if (!taken) _ = Passed(native, shift);
        });
    }

    [SupportedOSPlatform("windows")]
    private static bool Passed(System.Windows.UIElement native, KeyModifiers shift)
        => native.MoveFocus(new System.Windows.Input.TraversalRequest(shift is KeyModifiers.None
            ? System.Windows.Input.FocusNavigationDirection.Next : System.Windows.Input.FocusNavigationDirection.Previous));

    [SupportedOSPlatform("windows")]
    private bool LeftByTab(Seat seat, KeyEventArgs args) {
        if (args.Key is not Keys.Tab || seat.Form.IsNone || Docked is not { Loaded: true, Visible: true, ControlObject: System.Windows.UIElement native }) return false;
        Docked.ParentWindow?.Focus();
        return Passed(native, args.Modifiers.KeyModifiers & KeyModifiers.Shift);
    }

    internal bool Keyed(ConsoleKey key, KeyEventType phase, bool repeated) {
        int code = -(int)key;
        bool held = HeldKeys.ContainsKey(code);
        return phase is KeyEventType.KeyUp ? held && Released(Keyboard.Modifiers.KeyModifiers, code)
            : (!repeated || held) && !Disposed && Shown.Entering.IsNone && !Docked.HasFocus && !FloatHasFocus && !Views.Exists(static view => view.HoldsKeyboard)
                && (Pressed(code, (key, Keyboard.Modifiers.KeyModifiers), None) || held);
    }

    private bool Pressed(Option<int> code, (KeyEquivalent Key, KeyModifiers Modifiers) stroke, Option<Key> pane)
        => Struck(code, code.Bind(Holder) || pane || Shown.KeyboardOwner, stroke, code.Exists(HeldKeys.ContainsKey));

    private void Left(Seat seat) {
        Option<Key> owner = Shown.KeyboardOwner.Filter(key => Viewed(key).Exists(held => ReferenceEquals(held.Seat, seat)));
        seat.Text.Cancel();
        _ = Released(KeyModifiers.None);
        Cancelled(seat);
        Main.Post(() => owner.Filter(key => Shown.KeyboardOwner == Some(key) && !seat.Surface.IsDisposed && !seat.Surface.HasFocus && Viewed(key).Exists(static held => !held.HoldsKeyboard))
            .Iter(key => ignore(Sent(key, new InputEvent.Unfocused()))));
    }

    // --- [PACING]

    private bool Frames => !Disposed && Shown.Animates && ((Docked.Loaded && Docked.Visible) || Seats.Exists(static seat => seat.Form.Exists(static form => form.Visible)));

    protected override void Paced() {
        if (EtoAppearance.Wpf(Docked)) Rendering(Frames);
        else if (Frames) Kick();
    }

    [SupportedOSPlatform("windows")]
    private void Rendering(bool active) {
        if (active == _rendering) return;
        _rendering = active;
        if (active) System.Windows.Media.CompositionTarget.Rendering += Rendered;
        else System.Windows.Media.CompositionTarget.Rendering -= Rendered;
    }

    private void Kick() => Docked.Invalidate(new Rectangle(0, 0, 1, 1), invalidateChildren: false);

    private void Rendered(object? sender, EventArgs args) {
        if (Frames) Tick();
        else Paced();
    }

    private void Tick() => ignore(Sent(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L))));

    private void TickAfterPaint() {
        if (_awaitingTick || !Frames) return;
        _awaitingTick = true;
        Main.Post(() => {
            _awaitingTick = false;
            if (!Frames) return;
            Tick();
            if (Frames) Kick();
        });
    }

    private void Paint(Seat seat, PaintEventArgs args) {
        if (Disposed) return;
        Seq<PaneView> panes = Shown.Panes.Choose(pane => Viewed(pane.Key)).Filter(held => ReferenceEquals(held.Seat, seat)).Strict();
        Optional(seat.Surface.ParentWindow).Iter(window => ignore(Observed(Drawn(window.LogicalPixelSize), nameof(Paint))));
        if (seat.Form.IsNone && !EtoAppearance.Wpf(seat.Surface)) TickAfterPaint();

        Fin<Unit> Drawn(float scale) {
            RectangleF bounds = new(PointF.Empty, seat.Surface.Size);
            return seat.Backing.Drawn(args.Graphics, bounds, scale,
                canvas => panes.Iter(held => HostFaults.Observed(held.Draw(canvas), nameof(Paint), Faulted).ToOption().Iter(static lease => lease.Dispose())), args.ClipRectangle);
        }
    }

    // --- [REQUESTS]

    protected override Fin<Unit> Requested(HostRequest request)
        => request switch {
            HostRequest.Drag drag => Dragged(Seating(drag.Pane), drag),
            HostRequest.Copy copy => EtoTransfer.Copy(copy.Transfer),
            HostRequest.Paste paste => EtoTransfer.Copied.Map(paste.Answer).IfNone(unitIO).RunSafe(),
            HostRequest.Browse browse => fun(() => Main.Post(() => {
                if (!Disposed) _ = Observed(Try.lift(() => Seating(browse.Pane).Surface.Browse(browse.Rules, browse.Current)).Run()
                    .Bind(path => path.Map(browse.Answer).IfNone(unitIO).RunSafe()), nameof(HostRequest.Browse));
            }))(),
            HostRequest.Announce announce => fun(() => Announce(Views.Find(held => held.Pane.Accessibility.Find(announce.Element).IsSome)
                .Map(static held => held.Seat.Surface).IfNone(Docked), announce.Element, announce.Text, announce.Live))(),
            HostRequest.Haptic => unit,
        };

    private static void Announce(Drawable surface, Key element, string text, LiveRegion live) {
        if (OperatingSystem.IsMacOS()) AnnounceAppKit(surface, text, live);
        else if (EtoAppearance.Wpf(surface)) AnnounceWpf(surface, element, text, live);
    }

    [SupportedOSPlatform("macos")]
    private static void AnnounceAppKit(Drawable surface, string text, LiveRegion live) {
        if (surface.ControlObject is AppKit.NSView pane) _ = pane.Announced(text, live);
    }

    [SupportedOSPlatform("windows")]
    private static void AnnounceWpf(Drawable surface, Key element, string text, LiveRegion live) {
        if (surface.ControlObject is not System.Windows.UIElement native) return;
        AutomationPeer peer = Optional(UIElementAutomationPeer.CreatePeerForElement(native)).IfNone(() => new UIElementAutomationPeer(native));
        peer.RaiseNotificationEvent(AutomationNotificationKind.Other,
            live == LiveRegion.Assertive ? AutomationNotificationProcessing.ImportantMostRecent : AutomationNotificationProcessing.All, text, element.ToString());
    }

    private Seat Seating(Key pane) => Viewed(pane).Map(static held => held.Seat).IfNone(_docked);

    private Fin<Unit> Dragged(Seat seat, HostRequest.Drag request) {
        return request.Preview.Traverse(preview => {
            using ResourceLease drawn = preview.Retain();
            Bitmap made = new(Size.Max(new Size(1, 1), Size.Ceiling(new SizeF(preview.Bounds.Width, preview.Bounds.Height))), PixelFormat.Format32bppRgba);
            return RasterSurface.Paint(made, SKRectI.Create(made.Width, made.Height), 1f, canvas => {
                canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
                _renderer.Render(canvas, preview, PaneBackdrop.Empty).Run().Dispose();
            }).MapFail(error => fun(made.Dispose)().Return(error)).Map(_ => made);
        }).As().Map(image => {
            if (OperatingSystem.IsMacOS() && seat.Surface.Platform.IsMac) _ = DragAsync(image);
            else Main.Post(() => _ = DragAsync(image));
            return unit;
        });

        async Task DragAsync(Option<Bitmap> image)
            => ignore(Observed(await IO.liftVAsync(async () => {
                if (Disposed || !seat.Pane.ForAll(Panes.ContainsKey)) return unit;
                Uncapture(seat);
                PointF offset = image.Map(static made => new PointF(made.Width / 2f, made.Height / 2f)).IfNone(PointF.Empty);
                await EtoTransfer.DragAsync(seat.Surface, request.Transfer, DragEffects.All, image.ValueUnsafe(), offset, request.Outside).ConfigureAwait(true);
                return unit;
            }).Ensuring(IO.lift(() => Main.Run(() => image.Iter(static made => made.Dispose())))).RunSafeAsync().ConfigureAwait(true), nameof(Dragged)));
    }

    // --- [INPUT]

    private bool Sent(Option<Key> pane, InputEvent input) => Sent(input with { Pane = pane });

    private void ModifiersChanged(object? sender, EventArgs args)
        => _pointed.Iter(held => ignore(Sent(held.Seat.Pane, new InputEvent.Hover(At(held.Seat, held.At)) { Modifiers = Keyboard.Modifiers.KeyModifiers })));

    private void Observe(Seat seat) {
        Drawable surface = seat.Surface;
        MagnificationGesture magnified = new();
        RotationGesture rotated = new();
        surface.Gestures.Add(magnified);
        surface.Gestures.Add(rotated);
        surface.Paint += (_, args) => Paint(seat, args);
        surface.SizeChanged += Moved;
        surface.GotFocus += (_, _) => {
            if (seat.Form.IsNone && EtoAppearance.Wpf(surface)) EnteredByTab(surface);
            _ = Restaged();
        };
        surface.LostFocus += (_, _) => {
            Left(seat);
            _ = Restaged();
        };
        int clicks = 1;
        if (EtoAppearance.Wpf(surface)) ObserveNative(seat, count => clicks = count);
        else surface.MouseDoubleClick += (_, _) => clicks = 2;
        surface.MouseDown += (_, args) => {
            args.Handled = Pointed(seat, EditPhase.Begin, clicks, args);
            clicks = 1;
        };
        surface.MouseMove += (_, args) => args.Handled = Pointed(seat, EditPhase.Step, 0, args);
        surface.MouseUp += (_, args) => args.Handled = Pointed(seat, EditPhase.Commit, 0, args);
        surface.MouseLeave += (_, args) => {
            _pointed = _pointed.Filter(held => !ReferenceEquals(held.Seat, seat) || _pressed.IsSome);
            args.Handled = Sent(seat.Pane, new InputEvent.Hover(None) { Modifiers = args.Modifiers.KeyModifiers });
        };
        surface.MouseWheel += (_, args) => args.Handled = Sent(seat.Pane,
            new InputEvent.Scroll(EditPhase.Step, At(seat, args.Location), new Vector2(-args.Delta.Width, -args.Delta.Height)) {
                LinesPerNotch = EtoAppearance.Wpf(surface) ? Some(System.Windows.SystemParameters.WheelScrollLines).Filter(static lines => lines >= 0) : Some(1),
                Modifiers = args.Modifiers.KeyModifiers,
                IsDirectionInvertedFromDevice = args.IsDirectionInverted,
            });
        magnified.Activated += (_, _) => Gestured(at => new InputEvent.Magnify(EditPhase.Step, at, magnified.Magnification));
        rotated.Activated += (_, _) => Gestured(at => new InputEvent.Rotate(EditPhase.Step, at, float.DegreesToRadians(rotated.Rotation)));
        surface.TextInput += (_, args) => args.Cancel = seat.Text.Insert(args.Text);
        surface.KeyDown += (_, args) => {
            if (args.Handled || seat.Text.Composing || Views.Exists(held => ReferenceEquals(held.Seat, seat) && held.HoldsKeyboard)) return;
            Option<int> code = Some((int)args.Key).Filter(_ => !args.Modifiers.HasFlag(Keys.Application));
            args.Handled = args.Stroke.Exists(stroke => Pressed(code, stroke, seat.Pane)) || (EtoAppearance.Wpf(surface) && LeftByTab(seat, args));
        };
        surface.KeyUp += (_, args) => args.Handled |= Released(args.Modifiers.KeyModifiers, (int)args.Key);
        surface.DragEnter += (_, args) => args.Effects = Dropped(seat, EditPhase.Step, args);
        surface.DragOver += (_, args) => args.Effects = Dropped(seat, EditPhase.Step, args);
        surface.DragLeave += (_, args) => args.Effects = Dropped(seat, EditPhase.Cancel, args);
        surface.DragDrop += (_, args) => args.Effects = Dropped(seat, EditPhase.Commit, args);

        void Gestured(Func<SKPoint, InputEvent> made)
            => ignore(Sent(seat.Pane, made(At(seat, surface.PointFromScreen(Mouse.Position))) with { Modifiers = Keyboard.Modifiers.KeyModifiers }));
    }

    // --- [POINTER]

    private bool Pointed(Seat seat, EditPhase phase, int clicks, MouseEventArgs args) {
        if (_pressed.Exists(held => !ReferenceEquals(held.Seat, seat))) return false;
        Option<PointerButton> captured = _pressed.Map(static held => held.Button);
        Option<PointerButton> button = args.Buttons.Button;
        if (captured.IsSome && (phase == EditPhase.Begin || (phase == EditPhase.Commit && button.IsSome && captured != button))) return false;
        _pointed = (seat, args.Location);
        SKPoint at = At(seat, args.Location);
        bool taken = Sent(seat.Pane, (captured || button).Match<InputEvent>(
            Some: pressed => new InputEvent.Pointer(phase, at, pressed, clicks) { Stylus = EtoAppearance.Wpf(seat.Surface) ? Pen(seat.Surface, args) : None },
            None: () => new InputEvent.Hover(at)) with { Modifiers = args.Modifiers.KeyModifiers });
        if (phase == EditPhase.Commit) Uncapture(seat);
        else if (phase == EditPhase.Begin && button.IsSome && taken && !Disposed && !seat.Surface.IsDisposed && seat.Pane.ForAll(Panes.ContainsKey)) {
            _pressed = button.Map(pressed => (seat, pressed));
            if (!seat.Surface.IsMouseCaptured && !seat.Surface.CaptureMouse()) Cancelled(seat);
        }

        return taken;
    }

    private void Uncapture(Seat seat) {
        if (!_pressed.Exists(held => ReferenceEquals(held.Seat, seat))) return;
        _pressed = None;
        if (seat.Surface.IsMouseCaptured) seat.Surface.ReleaseMouseCapture();
    }

    private void Cancelled(Seat seat)
        => _pressed.Filter(held => ReferenceEquals(held.Seat, seat)).Iter(held => {
            Uncapture(seat);
            ignore(Sent(seat.Pane, new InputEvent.Pointer(EditPhase.Cancel, _pointed.Map(point => At(seat, point.At)).IfNone(SKPoint.Empty), held.Button, 0)));
        });

    [SupportedOSPlatform("windows")]
    private static Option<Stylus> Pen(Drawable surface, MouseEventArgs args)
        => Optional(System.Windows.Input.Stylus.CurrentStylusDevice).Map(stylus =>
            surface.ControlObject is System.Windows.UIElement element && stylus.GetStylusPoints(element) is [.., var point]
                ? new Stylus(Fraction.Clamped(point.PressureFactor), new Vector2(Tilt(point, System.Windows.Input.StylusPointProperties.XTiltOrientation),
                    Tilt(point, System.Windows.Input.StylusPointProperties.YTiltOrientation)), stylus.Inverted)
                : new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, stylus.Inverted));

    [SupportedOSPlatform("windows")]
    private static float Tilt(System.Windows.Input.StylusPoint point, System.Windows.Input.StylusPointProperty axis)
        => point.HasProperty(axis) && point.Description.GetPropertyInfo(axis) is { Resolution: > 0f and var scale, Unit: var unit }
            ? unit switch {
                System.Windows.Input.StylusPointPropertyUnit.Degrees => point.GetPropertyValue(axis) / scale / 90f,
                System.Windows.Input.StylusPointPropertyUnit.Radians => point.GetPropertyValue(axis) / scale / (float.Pi / 2f),
                _ => 0f,
            }
            : 0f;

    [SupportedOSPlatform("windows")]
    private void ObserveNative(Seat seat, Action<int> count) {
        if (seat.Surface.ControlObject is not System.Windows.UIElement native) return;
        native.LostMouseCapture += (_, _) => {
            if (!native.IsMouseCaptured) Cancelled(seat);
        };
        native.PreviewMouseDown += (_, args) => count(args.ClickCount);
    }

    private DragEffects Dropped(Seat seat, EditPhase phase, DragEventArgs args) {
        Option<DataTransfer> transfer = _dropping.Filter(held => ReferenceEquals(held.Seat, seat)).Map(static held => held.Transfer) || (phase == EditPhase.Cancel ? None : EtoTransfer.Read(args.Data));
        _dropping = transfer.Filter(_ => phase == EditPhase.Step).Map(held => (seat, held));
        return transfer.Exists(held => Sent(seat.Pane, new InputEvent.Drop(phase, At(seat, args.Location), held) { Modifiers = args.Modifiers.KeyModifiers }))
            ? args.AllowedEffects.Preferred : DragEffects.None;
    }

    // --- [CLEANUP]

    private void Forget(Seat seat) {
        _pointed = _pointed.Filter(held => !ReferenceEquals(held.Seat, seat));
        _dropping = _dropping.Filter(held => !ReferenceEquals(held.Seat, seat));
        Uncapture(seat);
    }

    protected override Seq<IO<Unit>> Ended
        => Seq(
            IO.lift(() => Attached(None)),
            IO.lift(() => Application.Instance.IsActiveChanged -= Moved),
            IO.lift(() => Keyboard.ModifiersChanged -= ModifiersChanged),
            IO.lift(Uncover),
            IO.lift(_appearing.Dispose),
            IO.lift(_renderer.Dispose),
            IO.lift(_properties.Dispose),
            _docked.Released);
}
