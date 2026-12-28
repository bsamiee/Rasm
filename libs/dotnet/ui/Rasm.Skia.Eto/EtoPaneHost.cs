using System.Numerics;
using System.Runtime.Versioning;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Eto;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EtoPaneHost : IOverlayHost {
    private sealed record NativeSlot(Panel Clip, PixelLayout Inner, Control Control);

    private sealed record Seat(Option<Key> Pane, Drawable Surface, PixelLayout Layout, RasterSurface Backing, Option<FloatingForm> Form) {
        internal required EtoTextInput Text { get; init; }

        internal IO<Unit> Released
            => (Seq(IO.lift(Text.Dispose))
                + Form.ToSeq().Bind(static form => Seq(IO.lift(form.Close), IO.lift(() => ignore(form.Content = null))))
                + Seq(IO.lift(() => ignore(Surface.Content = null)), IO.lift(Layout.Dispose), IO.lift(Surface.Dispose))
                + Form.ToSeq().Map(static form => IO.lift(form.Dispose))
                + Seq(IO.lift(Backing.Dispose))).RunEvery();
    }

    private sealed record Held(PresentedPane Pane, Seat Seat, PlacedControls<NativeSlot> Controls) {
        internal Option<ResourceLease> Lease { get; init; }
        internal bool Live { get; init; }
        internal Option<(Func<SKRect, AccessibilityTree, Seq<AccessibilityNotice>, HashMap<Key, Control>, Unit> Published, Action Released)> Spoken { get; init; }
    }

    private readonly TimeProvider _clock;
    private readonly EnvIO _observing = EnvIO.New(token: CancellationToken.None);
    private readonly CancellationTokenSource _prefetching = new();
    private readonly PaneRenderer _renderer;
    private readonly Seat _docked;
    private readonly EventHandler _rendered;
    private Func<HostSignal, IO<bool>> _answer = static _ => IO.pure(value: false);
    private HashMap<Key, Held> _panes;
    private HashMap<Key, Underlay> _underlays;
    private Option<CoveredWindows> _covered;
    private Option<Window> _window;
    private Option<(Seat Seat, DataTransfer Transfer)> _dropping;
    private HashMap<Keys, (Seat Seat, Option<Key> Pane, KeyEquivalent Name)> _struck;
    private Option<(Seat Seat, PointF At)> _pointed;
    private Option<Seat> _pressed;
    private Option<Stage> _staged;
    private (SKPoint Origin, SKPoint Shift) _placedAt;
    private int _clicks = 1;
    private int _presenting;
    private bool _deferredStage;
    private bool _carried;
    private bool _rendering;
    private bool _awaitingTick;
    private bool _disposed;

    public Func<Key, Option<AccessibilityNode>, IO<Control>> Native { get; init; } = static (_, _) => IO.lift<Control>(static () => new Panel());

    public Option<Action<Error>> Faulted { get; init; }

    public Drawable Docked => _docked.Surface;

    public FontCollection Fonts { get; } = new();

    private Presentation Shown { get; set; } = Presentation.Empty;

    public EtoPaneHost(TimeProvider clock) {
        _clock = clock;
        using (Bitmap probe = new(1, 1, PixelFormat.Format32bppRgba))
        using (BitmapData data = probe.Lock())
            _renderer = new PaneRenderer(new PaintDevice.Raster(), RasterSurface.Format(data), new SKSurfaceProperties(SKPixelGeometry.Unknown));
        _rendered = (_, _) => Ticked();
        _docked = Seated(None, None);
        EventHandler<EventArgs> staged = (_, _) => Staged();
        Docked.LoadComplete += (_, _) => {
            _window = Optional(Docked.ParentWindow);
            _window.Iter(window => {
                window.LogicalPixelSizeChanged += staged;
                window.LocationChanged += staged;
            });
            Attached();
        };
        Docked.UnLoad += (_, _) => {
            _window.Iter(window => {
                window.LogicalPixelSizeChanged -= staged;
                window.LocationChanged -= staged;
            });
            _window = None;
            Attached();
        };
        Docked.Shown += (_, _) => Attached();
        ignore(use(() => {
            Application.Instance.IsActiveChanged += staged;
            return staged;
        }, static held => Application.Instance.IsActiveChanged -= held)
            .Bind(_ => use(EtoAppearance.Watch(Docked, IO.lift(Restyled).Bind(_ => Appearance).Bind(read => IO.lift(() => ignore(Sent(read)))), Some(ReportFailure))))
            .Run(_observing));
        Keyboard.ModifiersChanged += ModifiersChanged;

        void Attached() {
            _ = SyncPacing();
            _ = Staged();
        }
    }

    private Seq<Seat> Seats => toSeq(_panes.Values).Map(static held => held.Seat).Filter(static seat => seat.Form.IsSome).Add(_docked);

    private void ReportFailure(Error error) => Faulted.Iter(log => log(error));

    // --- [STAGE]

    public IO<Stage> Stage => IO.lift(() => UiThread.Run(Measured));

    public IO<HostAppearance> Appearance => EtoAppearance.Read(Docked, Fonts);

    public IO<Unit> Cover(Seq<CoveredView> views)
        => IO.lift(() => UiThread.Run(Fin<Unit> () => {
            if (_disposed) return unit;
            if (!views.IsEmpty && !EtoAppearance.Wpf(Docked)) return Fault.Of(SkiaReason.Refused, Docked.Platform.ID);
            _covered.Iter(static held => {
                if (OperatingSystem.IsWindows()) held.Dispose();
            });
            _covered = views.IsEmpty || !OperatingSystem.IsWindows() ? None : Some(new CoveredWindows(views, () => ignore(Staged())));
            HashMap<Key, Underlay> uncovered = _underlays.Filter((key, _) => !views.Exists(view => view.Key == key));
            _underlays = _underlays.RemoveRange(uncovered.Keys);
            uncovered.Iter(static (_, held) => held.Dispose());
            _panes.Iter((_, held) => ignore(Framed(held.Seat, held.Pane)));
            return Staged();
        }));

    public IO<Unit> Beneath(Key view, Underlay underlay)
        => IO.lift(() => UiThread.Run(() => {
            if (_disposed) return fun(underlay.Dispose)();
            Option<Underlay> prior = _underlays.Find(view);
            _underlays = _underlays.AddOrUpdate(view, underlay);
            prior.Iter(static held => held.Dispose());
            _panes.Filter(held => held.Pane.Region == Some(view) && held.Pane.Samples && !held.Live).Iter((_, held) => ignore(Invalidated(held, [SKRect.Create(held.Pane.Frame.Size)])));
            return prior.Bind(static held => held.Tones) == underlay.Tones ? unit : Staged();
        }));

    private Seq<(CoveredView Covered, nint Root, SKRect Frame)> Regions
        => _covered.ToSeq().Bind(static held => OperatingSystem.IsWindows() ? held.Regions : []);

    private Option<nint> Rooted(Option<Key> region) {
        Seq<(CoveredView Covered, nint Root, SKRect Frame)> regions = Regions;
        return region.Bind(key => regions.Find(held => held.Covered.Key == key)).Map(static held => held.Root) || regions.Head.Map(static held => held.Root);
    }

    private static SKRect Union(Seq<SKRect> frames) => frames.Tail.Fold(frames.Head.IfNone(SKRect.Empty), SKRect.Union);

    private static SKRect Bounds(Seq<(CoveredView Covered, nint Root, SKRect Frame)> regions)
        => Union(regions.Head.ToSeq().Bind(first => regions.Filter(held => held.Root == first.Root)).Map(static held => held.Frame));

    private SKPoint Screened => Docked.Loaded && Docked.PointToScreen(PointF.Empty) is var at ? new SKPoint(at.X, at.Y) : SKPoint.Empty;

    private SKPoint Origin => Regions is { IsEmpty: false } regions ? Bounds(regions).Location : Screened;

    private float Scale
        => (_window.Map(static window => window.LogicalPixelSize) || (OperatingSystem.IsWindows() ? Rooted(None).Map(CoveredWindows.Scale) : None))
            .IfNone(static () => Screen.PrimaryScreen.LogicalPixelSize);

    private Stage Measured() {
        SKRect docked = SKRect.Create(Screened, new SKSize(Docked.Width, Docked.Height));
        Seq<(CoveredView Covered, nint Root, SKRect Frame)> regions = Regions;
        SKRect bounds = regions.IsEmpty ? docked : Bounds(regions);
        Option<nint> root = regions.Head.Map(static held => held.Root);
        bool visible = Docked.Loaded && Docked.Visible;
        return new Stage(SKRect.Create(bounds.Size), Scale) {
            Panel = Some(docked).Filter(frame => visible && !frame.IsEmpty)
                .Bind(frame => regions.IsEmpty ? Some((UnitPoint.Center, SKRect.Create(frame.Size))) : Layout.Stage.Edged(bounds, frame)),
            PanelFloats = OperatingSystem.IsWindows() && root.Exists(Apart),
            Regions = regions.Map(held => new StageRegion(held.Covered.Key, Local(held.Frame)) {
                Occupied = held.Covered.Occupied.Map(area => Within(held, area)).Strict(),
                Subjects = held.Covered.Subjects.Map(area => Within(held, area)).Strict(),
                Beneath = _underlays.Find(held.Covered.Key).Bind(underlay => underlay.TonesFrom(Viewed(held) - bounds.Location)),
                Window = Some(held.Root).Filter(own => root != Some(own)).Map(own => Local(Union(regions.Filter(other => other.Root == own).Map(static other => other.Frame)))),
            }).Strict(),
            Window = Docked.Parent is Window,
            Phase = (!regions.IsEmpty || visible, Application.Instance.IsActive && (_window.Exists(static window => window.HasFocus)
                || regions.Exists(static held => OperatingSystem.IsWindows() && CoveredWindows.IsForeground(held.Root))
                || Seats.Exists(static seat => seat.Form.Exists(static form => form.HasFocus)))) switch {
                    (false, _) => StagePhase.Hidden,
                    (true, false) => StagePhase.Inactive,
                    (true, true) => StagePhase.Active,
                },
        };

        SKRect Local(SKRect frame) => SKRect.Create(frame.Location - bounds.Location, frame.Size);

        SKRect Within((CoveredView Covered, nint Root, SKRect Frame) held, SKRect area)
            => Local(SKRect.Create(Viewed(held) + area.Location, area.Size));
    }

    [SupportedOSPlatform("windows")]
    private bool Apart(nint views) => _window.Exists(window => !CoveredWindows.Holds(views, window.NativeHandle));

    private static SKPoint Viewed((CoveredView Covered, nint Root, SKRect Frame) region)
        => region.Frame.Location - region.Covered.Part.Map(static part => part.Location).IfNone(SKPoint.Empty);

    private Unit Staged() {
        if (_disposed) return unit;
        if (_presenting > 0) return ignore(_deferredStage = true);
        (SKPoint origin, SKPoint shift) = (Origin, Origin - Screened);
        (bool moved, bool shifted) = (_placedAt.Origin != origin, _placedAt.Shift != shift);
        _placedAt = (origin, shift);
        if (moved) _panes.Iter((_, held) => ignore(Framed(held.Seat, held.Pane)));
        if (shifted) {
            _ = HostFaults.Observed(toSeq(_panes.Values).Filter(static held => held.Seat.Form.IsNone).Map(held => Filled(held, [])).RunEvery().RunSafe(), nameof(Staged), Some(ReportFailure));
            Docked.Invalidate(invalidateChildren: false);
        }

        Stage next = Measured();
        if (_staged == Some(next)) return unit;
        _staged = Some(next);
        return ignore(Sent(next));
    }

    private Unit Restyled()
        => _panes.Iter((key, held) => {
            Held next = Backed(held);
            _panes = _panes.AddOrUpdate(key, next);
            _ = Invalidated(next, [SKRect.Create(next.Pane.Frame.Size)]);
        });

    // --- [SEATS]

    private Seat Seated(Option<Key> pane, Option<FloatingForm> form) {
        PixelLayout layout = new();
        Drawable surface = new() { Content = layout, CanFocus = true, AllowDrop = true };
        Seat seat = new(pane, surface, layout, new RasterSurface(), form) {
            Text = new EtoTextInput(surface, () => Editing(surface),
                input => (input.Pane.IsSome || Shown.Entering.IsNone) && Sent(input.Pane || pane || Shown.KeyboardOwner, input),
                (key, area) => _panes.Find(key).Map(held => Local(held)).Map(local => new RectangleF(area.Left + local.X, area.Top + local.Y, area.Width, area.Height))),
        };
        Observe(seat);
        return seat;
    }

    private Option<TextSession> Editing(Drawable surface)
        => Shown.Entering.Filter(session => _panes.Find(session.Pane).Exists(held => ReferenceEquals(held.Seat.Surface, surface)));

    private SKPoint Local(Held held) => held.Seat.Form.IsSome ? SKPoint.Empty : held.Pane.Frame.Location + _placedAt.Shift;

    private SKPoint At(Seat seat, PointF location)
        => new SKPoint(location.X, location.Y) + seat.Pane.Bind(_panes.Find).Map(static held => held.Pane.Frame.Location).IfNone(() => SKPoint.Empty - _placedAt.Shift);

    private IO<Seat> Floated(PresentedPane pane)
        => IO.lift(() => Fault.Unless(!Regions.IsEmpty || Docked.ParentWindow is not null, SkiaReason.Refused, pane.Key))
            .Bind(_ => IO.lift(() => Seated(Some(pane.Key), Some(new FloatingForm { WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = false }))))
            .Transferring(seat => IO.lift(() => {
                seat.Form.Iter(form => {
                    form.Content = seat.Surface;
                    _ = Framed(seat, pane);
                    form.Closed += (_, _) => {
                        if (_panes.Find(pane.Key).Exists(held => ReferenceEquals(held.Seat, seat))) _ = Sent(Some(pane.Key), new InputEvent.Closed());
                    };
                    form.Show();
                });
                return seat;
            }), static seat => seat.Released);

    private Unit Framed(Seat seat, PresentedPane pane)
        => seat.Form.Iter(form => {
            if (Rooted(pane.Region).IfNone(0) is not 0 and var root && OperatingSystem.IsWindows()) CoveredWindows.Own(form, root);
            else if (Docked.ParentWindow is { } parent && !ReferenceEquals(form.Owner, parent)) form.Owner = parent;
            SKPoint at = Origin + pane.Frame.Location;
            Rectangle bounds = Rectangle.Round(new RectangleF(at.X, at.Y, pane.Frame.Width, pane.Frame.Height));
            if (form.Bounds != bounds) form.Bounds = bounds;
            if (form.Opacity != pane.Opacity) form.Opacity = pane.Opacity;
        });

    // --- [PRESENTING]

    public IO<Unit> Present(Presentation next)
        => IO.lift(() => UiThread.Run(Fin<Unit> () => {
            if (_disposed) return unit;
            _presenting++;
            try {
                return Presented(next).RunSafe();
            } finally {
                _presenting--;
                if (_presenting is 0 && _deferredStage) {
                    _deferredStage = false;
                    _ = Staged();
                }
            }
        }));

    private IO<Unit> Presented(Presentation next)
        => IO.lift(() => {
            Presentation prior = Shown;
            Shown = next;
            Seq<Held> gone = toSeq(_panes.Values).Filter(held => !next.Find(held.Pane.Key).Exists(pane => pane.Plane == held.Pane.Plane)).Strict();
            _panes = _panes.RemoveRange(gone.Map(static held => held.Pane.Key));
            HashSet<Key> kept = toHashSet(_panes.Keys);
            bool reclaim = Typing(prior) != Typing(next) || next.KeyboardOwner.Exists(key => next.Find(key).IsSome && !kept.Contains(key));
            return (next.Panes.Map(pane => Updated(pane, next, kept.Contains(pane.Key) ? prior : Presentation.Empty))
                + Seq(IO.lift(Stacked), IO.lift(Entered), IO.lift(() => reclaim ? Focusing() : unit))
                + gone.Map(Retired)
                + Seq(IO.lift(() => Seats.Iter(seat => seat.Surface.Cursor = next.Cursor.Cursor)), IO.lift(SyncPacing))).RunEvery();
        }).Flatten();

    private static (Option<Key> Owner, bool Visible, Option<Key> Field) Typing(Presentation shown)
        => (shown.KeyboardOwner, shown.KeyboardOwner.Bind(shown.Find).Exists(static pane => pane.Visible), shown.Entering.Map(static session => session.Field));

    private IO<Unit> Updated(PresentedPane pane, Presentation next, Presentation prior)
        => (from _ in IO.lift(() => Fault.Unless(pane.Plane != PanePlane.Framed, SkiaReason.Refused, pane.Key))
            from held in _panes.Find(pane.Key).Match(Some: static held => IO.pure(held), None: () => Opened(pane))
            from shown in IO.lift(() => Showed(held, pane))
            from filled in Filled(shown, next.Notices(prior, pane.Key))
            select filled)
            .Catch(error => IO.lift(() => {
                Option<Held> failed = _panes.Find(pane.Key);
                _panes = _panes.Remove(pane.Key);
                return failed.Map(Retired).IfNone(unitIO);
            }).Flatten().Bind(_ => IO.fail<Unit>(error))).As();

    private IO<Held> Opened(PresentedPane pane)
        => (pane.Plane == PanePlane.Docked ? IO.pure(_docked) : Floated(pane)).Bind(seat => IO.lift(() => {
            Held held = new(pane, seat, Slots(seat)) {
                Spoken = EtoAppearance.Wpf(Docked)
                    ? WpfAccessibility.Provided(seat.Layout, input => Sent(Some(pane.Key), input), () => _panes.Find(pane.Key).Map(found => Focused(found, editing: false)).IfNone(unit),
                        () => Shown.Entering.Filter(session => session.Pane == pane.Key))
                    : None,
            };
            _panes = _panes.AddOrUpdate(pane.Key, held);
            return held;
        }));

    private Held Showed(Held held, PresentedPane pane) {
        bool painted = held.Lease.IsNone || !ReferenceEquals(held.Pane.Painting, pane.Painting);
        bool restyled = held.Lease.IsNone || held.Pane.Backdrops != pane.Backdrops || held.Pane.Frame.Size != pane.Frame.Size;
        bool moved = restyled || held.Pane.Region != pane.Region || held.Pane.Frame != pane.Frame || held.Pane.Clip != pane.Clip || held.Pane.Opacity != pane.Opacity;
        if (moved) _ = Invalidated(held, [SKRect.Create(held.Pane.Frame.Size)]);
        Held next = held with { Pane = pane, Lease = painted ? Some(pane.Painting.Retain()) : held.Lease };
        next = restyled ? Backed(next) : next;
        _panes = _panes.AddOrUpdate(pane.Key, next);
        if (moved) _ = Framed(next.Seat, pane);
        _ = (painted, moved) switch {
            (_, true) => Invalidated(next, [SKRect.Create(pane.Frame.Size)]),
            (true, false) => Invalidated(next, pane.Damage.Filter(damage => ReferenceEquals(damage.Since, held.Pane.Painting)).Map(static damage => damage.Area).IfNone([pane.Painting.Bounds])),
            (false, false) => unit,
        };
        if (painted) {
            held.Lease.Iter(static lease => lease.Dispose());
            Prefetch(next);
        }

        return next;
    }

    private static Held Backed(Held held)
        => held with { Live = held.Seat.Form.Exists(form => EtoAppearance.Wpf(form) && WpfBackdrop.Apply(form, held.Pane.Frame.Size, held.Pane.Backdrops)) };

    private void Prefetch(Held held)
        => _renderer.Prefetch(held.Pane.Painting, Scale, () => ignore(UiThread.Post(() => _panes.Find(held.Pane.Key).Filter(current => ReferenceEquals(current.Seat, held.Seat))
                .Iter(current => ignore(Invalidated(current, [SKRect.Create(current.Pane.Frame.Size)]))))),
            error => ignore(HostFaults.Recorded(nameof(Prefetch), error, Some(ReportFailure))), _prefetching.Token);

    private IO<Unit> Retired(Held held)
        => (Seq(
                IO.lift(() => _pressed.Filter(seat => seat.Pane.IsSome && ReferenceEquals(seat, held.Seat)).Iter(Released)),
                held.Controls.Released,
                IO.lift(() => held.Spoken.Iter(static spoken => spoken.Released())),
                IO.lift(() => held.Lease.Iter(static lease => lease.Dispose())))
            + (held.Seat.Form.ValueUnsafe() is { } form
                ? Seq(IO.lift(() => form.HasFocus && Shown.KeyboardOwner.IsNone ? Returned(held.Pane.Region) : unit), held.Seat.Released)
                : Seq(IO.lift(() => Invalidated(held, [SKRect.Create(held.Pane.Frame.Size)]))))).RunEvery();

    // --- [CONTROLS]

    private IO<Unit> Filled(Held held, Seq<AccessibilityNotice> notices) {
        SKPoint origin = Local(held);
        return held.Controls.Show(held.Pane, origin).Bind(_ => IO.lift(() => {
            HashMap<Key, NativeSlot> placed = held.Controls.Controls;
            toSeq(placed.Values).Iter(slot => {
                if (EtoAppearance.Wpf(slot.Clip)) Fade(slot.Clip, float.Min(held.Pane.Opacity, 1f));
            });
            return held.Spoken.Iter(spoken => ignore(spoken.Published(SKRect.Create(origin, held.Pane.Frame.Size), held.Pane.Accessibility, notices,
                placed.Map(static slot => slot.Control))));
        }));
    }

    private Unit Stacked()
        => EtoAppearance.Wpf(Docked) ? Raised() : unit;

    [SupportedOSPlatform("windows")]
    private Unit Raised()
        => toSeq(Shown.Panes.Index()).Iter(row => _panes.Find(row.Item.Key).Filter(static held => held.Seat.Form.IsNone)
            .Iter(held => toSeq(held.Controls.Controls.Values).Iter(slot => {
                if (slot.Clip.ControlObject is System.Windows.UIElement element) System.Windows.Controls.Panel.SetZIndex(element, row.Index);
            })));

    private PlacedControls<NativeSlot> Slots(Seat seat)
        => new(
            (key, at, node) => Native(key, node).Bind(control => IO.lift(() => new NativeSlot(new Panel(), new PixelLayout(), control)).Transferring(placed => IO.lift(() => {
                placed.Clip.Content = placed.Inner;
                if (EtoAppearance.Wpf(placed.Clip)) ClipToBounds(placed.Clip);
                placed.Inner.Add(placed.Control, 0, 0);
                seat.Layout.Add(placed.Clip, 0, 0);
                _ = Slotted(seat, placed, at);
                return placed;
            }), Detached)),
            (placed, at) => IO.lift(() => Slotted(seat, placed, at)),
            Detached);

    private IO<Unit> Detached(NativeSlot placed)
        => Seq(IO.lift(placed.Control.Detach), IO.lift(placed.Clip.Detach), IO.lift(() => ignore(placed.Clip.Content = null)), IO.lift(placed.Inner.Dispose), IO.lift(placed.Clip.Dispose)).RunEvery()
            .Catch(error => IO.lift(() => HostFaults.Recorded(nameof(Detached), error, Some(ReportFailure)))).As();

    private static Unit Slotted(Seat seat, NativeSlot placed, (SKRect Frame, SKRect Clip) at) {
        SKRectI clip = SKRectI.Ceiling(at.Clip, outwards: true);
        SKRectI control = SKRectI.Round(SKRect.Create(at.Frame.Location - new SKPoint(clip.Left, clip.Top), at.Frame.Size));
        placed.Clip.Visible = !clip.IsEmpty;
        seat.Layout.Move(placed.Clip, clip.Left, clip.Top);
        placed.Inner.Move(placed.Control, control.Left, control.Top);
        placed.Clip.Size = new Size(clip.Width, clip.Height);
        placed.Control.Size = new Size(control.Width, control.Height);
        return unit;
    }

    [SupportedOSPlatform("windows")]
    private static void ClipToBounds(Panel clip) {
        if (clip.ControlObject is System.Windows.UIElement native) native.ClipToBounds = true;
    }

    [SupportedOSPlatform("windows")]
    private static void Fade(Panel clip, float opacity) {
        if (clip.ControlObject is System.Windows.UIElement native) native.Opacity = opacity;
    }

    // --- [KEYBOARD_FOCUS]

    private Unit Entered() => Seats.Iter(seat => ignore(seat.Text.Follow()));

    private Unit Focusing()
        => Shown.KeyboardOwner.Bind(_panes.Find).Filter(static held => held.Pane.Visible).Match(
            Some: held => Focused(held, Shown.Entering.IsSome),
            None: () => {
                Option<Option<Key>> left = toSeq(_panes.Values).Find(static held => held.Seat.Form.Exists(static form => form.HasFocus)).Map(static held => held.Pane.Region)
                    || Some(Option<Key>.None).Filter(_ => _carried && _window.Exists(static window => window.HasFocus));
                _carried = false;
                return left.Iter(region => ignore(Returned(region)));
            });

    private Unit Focused(Held held, bool editing) {
        if (held.Seat.Surface.HasFocus || (!editing && PlacedFocus(held))) return unit;
        _carried = held.Seat.Form.IsNone && Seats.Exists(static seat => seat.Form.Exists(static form => form.HasFocus));
        if (_carried) _window.Iter(static window => window.Focus());
        held.Seat.Form.Filter(static form => !form.HasFocus).Iter(static form => form.Focus());
        held.Seat.Surface.Focus();
        return unit;
    }

    private Unit Returned(Option<Key> region) {
        if (Rooted(region).IfNone(0) is not 0 and var root && OperatingSystem.IsWindows()) CoveredWindows.Activate(root);
        else Docked.ParentWindow?.Focus();
        return unit;
    }

    private static bool PlacedFocus(Held held)
        => held.Controls.Controls.Values.Any(static slot => slot.Control.HasFocus || (EtoAppearance.Wpf(slot.Clip) && KeyboardWithin(slot.Clip)));

    [SupportedOSPlatform("windows")]
    private static bool KeyboardWithin(Control control) => control.ControlObject is System.Windows.UIElement { IsKeyboardFocusWithin: true };

    [SupportedOSPlatform("windows")]
    private void EnteredByTab(Drawable surface) {
        if (!System.Windows.Input.Keyboard.IsKeyDown(System.Windows.Input.Key.Tab) || surface.ControlObject is not System.Windows.UIElement native) return;
        KeyModifiers shift = Keyboard.Modifiers.KeyModifiers & KeyModifiers.Shift;
        _ = UiThread.Post(() => {
            if (_disposed || Shown.KeyboardOwner.IsSome || !native.IsKeyboardFocused) return;
            bool taken = Shown.Panes.Find(static pane => pane.Plane == PanePlane.Docked && pane.Visible)
                .Exists(pane => Sent(Some(pane.Key), new InputEvent.Pressed(ConsoleKey.Tab) { Modifiers = shift }));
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

    private void Left(Seat seat) {
        seat.Text.Cancel();
        HashMap<Keys, (Seat Seat, Option<Key> Pane, KeyEquivalent Name)> struck = _struck.Filter(held => ReferenceEquals(held.Seat, seat));
        Option<Key> owner = Shown.KeyboardOwner.Filter(key => _panes.Find(key).Exists(held => ReferenceEquals(held.Seat, seat)));
        _struck = _struck.RemoveRange(struck.Keys);
        Cancelled(seat);
        _ = UiThread.Post(() => {
            struck.Iter((_, held) => ignore(Sent(held.Pane.Filter(Known), new InputEvent.Released(held.Name))));
            owner.Filter(key => Shown.KeyboardOwner == Some(key) && !seat.Surface.IsDisposed && !seat.Surface.HasFocus && _panes.Find(key).Exists(static held => !PlacedFocus(held)))
                .Iter(key => ignore(Sent(Some(key), new InputEvent.Unfocused())));
        });
    }

    // --- [SIGNALS]

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer) => IO.lift(() => UiThread.Run(() => ignore(_answer = answer)));

    public IO<T> Invoke<T>(IO<T> work) => IO.liftVAsync(environment => UiThread.RunAsync(() => work.RunAsync(environment)));

    private bool Sent(HostSignal signal)
        => !_disposed && HostFaults.Observed(_answer(signal).RunSafe(), nameof(Sent), Some(ReportFailure)).IfFail(alternative: false);

    private bool Sent(Option<Key> pane, InputEvent input) => Sent(input with { Pane = pane });

    // --- [PACING]

    private bool Frames => !_disposed && Shown.Animates && ((Docked.Loaded && Docked.Visible) || Seats.Exists(static seat => seat.Form.Exists(static form => form.Visible)));

    private Unit SyncPacing() {
        if (EtoAppearance.Wpf(Docked)) Rendering(Frames);
        else if (Frames) Kicked();
        return unit;
    }

    [SupportedOSPlatform("windows")]
    private void Rendering(bool active) {
        if (active == _rendering) return;
        _rendering = active;
        if (active) System.Windows.Media.CompositionTarget.Rendering += _rendered;
        else System.Windows.Media.CompositionTarget.Rendering -= _rendered;
    }

    private void Kicked() => Docked.Invalidate(new Rectangle(Point.Empty, new Size(1, 1)), invalidateChildren: false);

    private void Ticked() {
        if (Frames) ignore(Sent(NodaTime.Duration.FromTimeSpan(_clock.GetElapsedTime(0L))));
        else ignore(SyncPacing());
    }

    private void TickAfterPaint() {
        if (_awaitingTick || !Frames) return;
        _awaitingTick = true;
        _ = UiThread.Post(() => {
            _awaitingTick = false;
            if (!Frames) return;
            Ticked();
            if (Frames) Kicked();
        });
    }

    // --- [DRAWING]

    private Unit Invalidated(Held held, Seq<SKRect> areas) {
        SKPoint local = Local(held);
        return areas.Iter(area => held.Seat.Surface.Invalidate(
            Rectangle.Ceiling(new RectangleF(area.Left + local.X, area.Top + local.Y, area.Width, area.Height)), invalidateChildren: false));
    }

    private void Paint(Seat seat, PaintEventArgs args) {
        if (_disposed) return;
        Seq<Held> panes = Shown.Panes.Choose(pane => _panes.Find(pane.Key)).Filter(held => ReferenceEquals(held.Seat, seat)).Strict();
        Optional(seat.Surface.ParentWindow).Iter(window => ignore(HostFaults.Observed(
            seat.Backing.Drawn(args.Graphics, new RectangleF(PointF.Empty, seat.Surface.Size), window.LogicalPixelSize, canvas => panes.Iter(held => Drawn(canvas, held)), args.ClipRectangle),
            nameof(Paint), Some(ReportFailure))));
        if (seat.Form.IsNone && !EtoAppearance.Wpf(seat.Surface)) TickAfterPaint();
    }

    private void Drawn(SKCanvas canvas, Held held) {
        using SKAutoCanvasRestore restored = new(canvas);
        bool floated = held.Seat.Form.IsSome;
        canvas.Translate(Local(held));
        canvas.ClipRect(floated ? SKRect.Create(held.Pane.Frame.Size) : held.Pane.LocalClip);
        PaneBackdrop beneath = new() {
            Native = held.Live,
            Behind = from key in held.Pane.Region
                     where !held.Live
                     from underlay in _underlays.Find(key)
                     from region in Regions.Find(covered => covered.Covered.Key == key)
                     from picture in underlay.Behind(held.Pane, Viewed(region) - Origin, new PaintDevice.Raster())
                     select picture,
        };
        _ = HostFaults.Observed(_renderer.Render(canvas, held.Pane.Painting, beneath, opacity: floated ? 1f : held.Pane.Opacity).Map(static lease => fun(lease.Dispose)()).RunSafe(),
            nameof(Drawn), Some(ReportFailure));
    }

    // --- [REQUESTS]

    public IO<Unit> Request(HostRequest request)
        => IO.lift(() => UiThread.Run(Fin<Unit> () => _disposed ? unit : request switch {
            HostRequest.Drag drag => Dragged(Seating(drag.Pane), drag),
            HostRequest.Copy copy => EtoTransfer.Copy(copy.Transfer),
            HostRequest.Paste paste => EtoTransfer.Read(Clipboard.Instance).Map(paste.Answer).IfNone(unitIO).RunSafe(),
            HostRequest.Browse browse => UiThread.Post(() => {
                if (!_disposed)
                    _ = HostFaults.Observed(Try.lift(() => Seating(browse.Pane).Surface.Browse(browse.Rules, browse.Current)).Run()
                        .Bind(path => path.Map(browse.Answer).IfNone(unitIO).RunSafe()), nameof(HostRequest.Browse), Some(ReportFailure));
            }),
            HostRequest.Announce announce => (toSeq(_panes.Values).Find(held => held.Pane.Accessibility.Find(announce.Element).IsSome) || toSeq(_panes.Values).Head)
                .Iter(held => ignore(HostFaults.Observed(Filled(held, [new AccessibilityNotice.Announced(announce.Element, announce.Text, announce.Live)]).RunSafe(),
                    nameof(HostRequest.Announce), Some(ReportFailure)))),
            HostRequest.Haptic => unit,
        }));

    private Seat Seating(Key pane) => _panes.Find(pane).Map(static held => held.Seat).IfNone(_docked);

    private Fin<Unit> Dragged(Seat seat, HostRequest.Drag request) {
        return request.Preview.Traverse(preview => {
            using ResourceLease drawn = preview.Retain();
            Bitmap made = new(Size.Max(new Size(1, 1), Size.Ceiling(new SizeF(preview.Bounds.Width, preview.Bounds.Height))), PixelFormat.Format32bppRgba);
            return RasterSurface.Paint(made, SKRectI.Create(made.Width, made.Height), 1f, canvas => {
                canvas.Translate(-preview.Bounds.Left, -preview.Bounds.Top);
                _renderer.Render(canvas, preview, PaneBackdrop.Empty).Run().Dispose();
            }).MapFail(error => fun(made.Dispose)().Return(error)).Map(_ => made);
        }).As().Map(image => OperatingSystem.IsMacOS() && seat.Surface.Platform.IsMac ? Begun(image) : UiThread.Post(() => ignore(Begun(image))));

        Unit Begun(Option<Bitmap> image) {
            _ = DragAsync(image);
            return unit;
        }

        async Task DragAsync(Option<Bitmap> image) {
            Fin<Unit> outcome = await IO.liftVAsync(async () => {
                if (_disposed || !seat.Pane.ForAll(_panes.ContainsKey)) return unit;
                Released(seat);
                PointF offset = image.Map(static made => new PointF(made.Width / 2f, made.Height / 2f)).IfNone(PointF.Empty);
                await EtoTransfer.DragAsync(seat.Surface, request.Transfer, DragEffects.All, image.ValueUnsafe(), offset, request.Outside).ConfigureAwait(true);
                return unit;
            }).Ensuring(IO.lift(() => UiThread.Run(() => image.Iter(static made => made.Dispose())))).RunSafeAsync().ConfigureAwait(true);
            _ = HostFaults.Observed(outcome, nameof(Dragged), Some(ReportFailure));
        }
    }

    // --- [KEYS]

    private bool Struck(Seat seat, KeyEventArgs args) {
        Option<(Seat Seat, Option<Key> Pane, KeyEquivalent Name)> prior = _struck.Find(args.Key);
        Option<Key> pane = prior.Bind(static held => held.Pane).Filter(Known) || seat.Pane || Shown.KeyboardOwner;
        Option<(KeyEquivalent Key, KeyModifiers Modifiers)> taken = args.Stroke
            .Filter(stroke => Sent(pane, new InputEvent.Pressed(stroke.Key) { Modifiers = stroke.Modifiers, Repeated = prior.IsSome }));
        taken.Iter(stroke => _struck = _struck.AddOrUpdate(args.Key, (seat, pane, stroke.Key)));
        return taken.IsSome;
    }

    private bool Known(Key pane) => _panes.ContainsKey(pane) || Shown.KeyboardOwner == Some(pane);

    private bool Released(KeyEventArgs args) {
        Option<(Seat Seat, Option<Key> Pane, KeyEquivalent Name)> struck = _struck.Find(args.Key);
        _struck = _struck.Remove(args.Key);
        return struck.Exists(held => Sent(held.Pane.Filter(Known), new InputEvent.Released(held.Name) { Modifiers = args.Modifiers.KeyModifiers }));
    }

    private void ModifiersChanged(object? sender, EventArgs args)
        => _pointed.Iter(held => ignore(Sent(held.Seat.Pane, new InputEvent.Hover(At(held.Seat, held.At)) { Modifiers = Keyboard.Modifiers.KeyModifiers })));

    // --- [POINTER]

    private void Observe(Seat seat) {
        Drawable surface = seat.Surface;
        MagnificationGesture magnified = new();
        RotationGesture rotated = new();
        surface.Gestures.Add(magnified);
        surface.Gestures.Add(rotated);
        surface.Paint += (_, args) => Paint(seat, args);
        surface.SizeChanged += (_, _) => ignore(Staged());
        surface.GotFocus += (_, _) => {
            if (seat.Form.IsNone && EtoAppearance.Wpf(surface)) EnteredByTab(surface);
            _ = Staged();
        };
        surface.LostFocus += (_, _) => {
            Left(seat);
            _ = Staged();
        };
        if (EtoAppearance.Wpf(surface)) ObserveNative(seat);
        surface.MouseDown += (_, args) => args.Handled = Pressed(seat, _clicks, args);
        surface.MouseDoubleClick += (_, args) => args.Handled = Pressed(seat, 2, args);
        surface.MouseMove += (_, args) => args.Handled = Pointed(seat, EditPhase.Step, 0, args);
        surface.MouseUp += (_, args) => {
            args.Handled = Pointed(seat, EditPhase.Commit, 0, args);
            if (args.Buttons.HasFlag(MouseButtons.Primary)) Released(seat);
        };
        surface.MouseLeave += (_, args) => {
            _pointed = _pointed.Filter(held => !ReferenceEquals(held.Seat, seat) || _pressed.IsSome);
            args.Handled = Sent(seat.Pane, new InputEvent.Hover(None) { Modifiers = args.Modifiers.KeyModifiers });
        };
        surface.MouseWheel += (_, args) => args.Handled = Sent(seat.Pane,
            new InputEvent.Scroll(EditPhase.Step, At(seat, args.Location), new Vector2(-args.Delta.Width, -args.Delta.Height)
                * (EtoAppearance.Wpf(surface) ? Notched(surface.Height) : SystemFonts.Default().LineHeight)) {
                Modifiers = args.Modifiers.KeyModifiers,
                IsDirectionInvertedFromDevice = args.IsDirectionInverted,
            });
        magnified.Activated += (_, _) => Gestured(at => new InputEvent.Magnify(EditPhase.Step, at, magnified.Magnification));
        rotated.Activated += (_, _) => Gestured(at => new InputEvent.Rotate(EditPhase.Step, at, float.DegreesToRadians(rotated.Rotation)));
        surface.TextInput += (_, args) => args.Cancel = seat.Text.Insert(args.Text);
        surface.KeyDown += (_, args) => args.Handled = Struck(seat, args) || (EtoAppearance.Wpf(surface) && LeftByTab(seat, args));
        surface.KeyUp += (_, args) => args.Handled = Released(args);
        surface.DragEnter += (_, args) => args.Effects = Dropped(seat, EditPhase.Step, args);
        surface.DragOver += (_, args) => args.Effects = Dropped(seat, EditPhase.Step, args);
        surface.DragLeave += (_, args) => args.Effects = Dropped(seat, EditPhase.Cancel, args);
        surface.DragDrop += (_, args) => args.Effects = Dropped(seat, EditPhase.Commit, args);

        void Gestured(Func<SKPoint, InputEvent> made)
            => _pointed.Filter(held => ReferenceEquals(held.Seat, seat))
                .Iter(held => ignore(Sent(seat.Pane, made(At(seat, held.At)) with { Modifiers = Keyboard.Modifiers.KeyModifiers })));
    }

    private bool Pointed(Seat seat, EditPhase phase, int clicks, MouseEventArgs args) {
        _pointed = (seat, args.Location);
        SKPoint at = At(seat, args.Location);
        return Sent(seat.Pane, args.Buttons.Button.Match<InputEvent>(
            Some: button => new InputEvent.Pointer(phase, at, button, clicks) { Stylus = EtoAppearance.Wpf(Docked) ? Pen(args) : None },
            None: () => new InputEvent.Hover(at)) with { Modifiers = args.Modifiers.KeyModifiers });
    }

    private bool Pressed(Seat seat, int clicks, MouseEventArgs args) {
        bool taken = Pointed(seat, EditPhase.Begin, clicks, args);
        if (taken && args.Buttons.HasFlag(MouseButtons.Primary) && seat.Pane.ForAll(_panes.ContainsKey)) {
            _pressed = seat;
            if (!seat.Surface.CaptureMouse()) Cancelled(seat);
        }

        return taken;
    }

    private void Released(Seat seat) {
        _pressed = None;
        if (seat.Surface.IsMouseCaptured) seat.Surface.ReleaseMouseCapture();
    }

    private void Cancelled(Seat seat)
        => _pressed.Filter(held => ReferenceEquals(held, seat)).Iter(_ => {
            Released(seat);
            ignore(Sent(seat.Pane, new InputEvent.Pointer(EditPhase.Cancel, _pointed.Map(held => At(seat, held.At)).IfNone(SKPoint.Empty), PointerButton.Primary, 0)));
        });

    [SupportedOSPlatform("windows")]
    private static Option<Stylus> Pen(MouseEventArgs args)
        => System.Windows.Input.Stylus.CurrentStylusDevice is { } stylus ? Some(new Stylus(Fraction.Clamped(args.Pressure), Vector2.Zero, stylus.Inverted)) : None;

    [SupportedOSPlatform("windows")]
    private void ObserveNative(Seat seat) {
        if (seat.Surface.ControlObject is not System.Windows.UIElement native) return;
        native.LostMouseCapture += (_, _) => Cancelled(seat);
        native.PreviewMouseDown += (_, args) => _clicks = args.ClickCount;
    }

    [SupportedOSPlatform("windows")]
    private static float Notched(float page)
        => System.Windows.SystemParameters.WheelScrollLines switch {
            < 0 => page,
            var lines => lines * SystemFonts.Default().LineHeight,
        };

    private DragEffects Dropped(Seat seat, EditPhase phase, DragEventArgs args) {
        Option<DataTransfer> transfer = _dropping.Filter(held => ReferenceEquals(held.Seat, seat)).Map(static held => held.Transfer) || (phase == EditPhase.Cancel ? None : EtoTransfer.Read(args.Data));
        _dropping = transfer.Filter(_ => phase == EditPhase.Step).Map(held => (seat, held));
        return transfer.Exists(held => Sent(seat.Pane, new InputEvent.Drop(phase, At(seat, args.Location), held) { Modifiers = args.Modifiers.KeyModifiers }))
            ? args.AllowedEffects : DragEffects.None;
    }

    // --- [CLEANUP]

    public void Dispose()
        => ignore(UiThread.Run(() => {
            if (_disposed) return unit;
            _disposed = true;
            Keyboard.ModifiersChanged -= ModifiersChanged;
            Shown = Presentation.Empty;
            _answer = static _ => IO.pure(value: false);
            (Seq<Held> panes, Seq<Underlay> underlays, Option<CoveredWindows> covered) = (toSeq(_panes.Values).Strict(), toSeq(_underlays.Values).Strict(), _covered);
            (_panes, _underlays, _covered, _struck, _pointed, _dropping, _staged) = ([], [], None, [], None, None, None);
            return HostFaults.Observed((Seq(
                IO.lift(_prefetching.Cancel),
                IO.lift(_prefetching.Dispose),
                IO.lift(SyncPacing),
                IO.lift(() => Released(_docked)))
                + panes.Map(Retired)
                + underlays.Map(static held => IO.lift(held.Dispose))
                + Seq(
                    IO.lift(() => covered.Iter(static held => {
                        if (OperatingSystem.IsWindows()) held.Dispose();
                    })),
                    IO.lift(_observing.Dispose),
                    IO.lift(_renderer.Dispose),
                    IO.lift(Fonts.Dispose),
                    _docked.Released)).RunEvery().RunSafe(), nameof(Dispose), Some(ReportFailure));
        }));
}
